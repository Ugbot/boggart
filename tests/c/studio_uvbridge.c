#include "uvbridge.h"
#include <stdio.h>
#include <stdlib.h>
#define CHECK(c) do { if (!(c)) { fprintf(stderr,"line %d: %s (%s)\n",__LINE__,#c,SDL_GetError()); exit(1); } } while (0)
static SDL_ThreadID owner;
static unsigned callbacks;
static void fired(uv_timer_t *timer) { CHECK(SDL_GetCurrentThreadID()==owner); callbacks++; uv_timer_stop(timer); }
static void asynchronous(uv_async_t *async) { (void)async; CHECK(SDL_GetCurrentThreadID()==owner); callbacks++; }
static int sender(void *context) { SDL_Delay(20); CHECK(!uv_async_send(context)); return 0; }
/* Waits end on their condition; the caps only bound a hang, so they are
 * generous enough for a loaded machine (ctest -j alongside other suites). */
static void wake(uvbridge *bridge) {
  SDL_Event event; CHECK(SDL_WaitEventTimeout(&event,10000)); CHECK(event.type==uvbridge_event_type(bridge));
}
/* The waiter is parked in poll once its poll count stops moving: arming
 * interrupts it through the control pipe, so it may go round once or twice
 * draining that pipe before it settles. A fixed delay was too short when the
 * waiter thread was not scheduled in time. */
static uvbridge_stats settled(uvbridge *bridge) {
  uvbridge_stats last=uvbridge_get_stats(bridge);
  for (int i=0;i<1000;i++) {
    SDL_Delay(20); uvbridge_stats now=uvbridge_get_stats(bridge);
    if (now.polls==last.polls && now.wakes==last.wakes) return now;
    last=now;
  }
  CHECK(!"waiter never settled"); return last;
}
/* The waiter counts a wake just after SDL_PushEvent, so the event can be
 * read before the count moves. */
static uvbridge_stats wakes_reach(uvbridge *bridge,uint64_t wakes) {
  for (int i=0;i<1000;i++) { uvbridge_stats s=uvbridge_get_stats(bridge); if (s.wakes>=wakes) return s; SDL_Delay(5); }
  CHECK(!"wake never counted"); return uvbridge_get_stats(bridge);
}
int main(void) {
  CHECK(SDL_Init(SDL_INIT_EVENTS)); owner=SDL_GetCurrentThreadID(); uv_loop_t loop; CHECK(!uv_loop_init(&loop));
  uv_async_t async; CHECK(!uv_async_init(&loop,&async,asynchronous));
  uvbridge *bridge=uvbridge_create(&loop); CHECK(bridge);
  uv_run(&loop,UV_RUN_NOWAIT); uvbridge_arm(bridge);
  /* create arms before the loop has registered its watchers, and libuv then
   * asks for a run (timeout 0). If the waiter gets there before this arm, that
   * wake is real and already queued: count from here, and drop it. */
  uvbridge_stats before=settled(bridge); uint64_t base=before.wakes; SDL_Event event;
  SDL_FlushEvent(uvbridge_event_type(bridge));
  CHECK(!SDL_WaitEventTimeout(&event,100)); uvbridge_stats quiet=uvbridge_get_stats(bridge);
  CHECK(quiet.wakes==base && quiet.polls==before.polls); /* blocked, not spinning */
  SDL_Thread *thread=SDL_CreateThread(sender,"bridge-test-sender",&async); CHECK(thread);
  wake(bridge); SDL_WaitThread(thread,NULL); CHECK(!callbacks);
  before=wakes_reach(bridge,base+1); SDL_Delay(50); quiet=uvbridge_get_stats(bridge);
  CHECK(before.wakes==base+1 && quiet.wakes==base+1 && quiet.polls==before.polls); /* coalesced until dispatch */
  uv_run(&loop,UV_RUN_NOWAIT); CHECK(callbacks==1);
  uv_timer_t timer; CHECK(!uv_timer_init(&loop,&timer)); CHECK(!uv_timer_start(&timer,fired,30,0));
  uv_run(&loop,UV_RUN_NOWAIT); uvbridge_arm(bridge); wake(bridge);
  uv_run(&loop,UV_RUN_NOWAIT); CHECK(callbacks==2);
  uv_close((uv_handle_t *)&timer,NULL); uv_close((uv_handle_t *)&async,NULL); uv_run(&loop,UV_RUN_NOWAIT);
  uvbridge_arm(bridge); before=settled(bridge); SDL_Delay(30); quiet=uvbridge_get_stats(bridge);
  CHECK(!quiet.armed && quiet.wakes==before.wakes); /* empty loop parks too */
  uvbridge_destroy(bridge); CHECK(!uv_loop_close(&loop)); SDL_Quit();
  puts("SDL/libuv waiter: idle blocking, coalesced I/O/timer wakes, main-thread callbacks and joined shutdown pass"); return 0;
}

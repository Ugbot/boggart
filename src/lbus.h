/* lbus.h -- the C side of the fabric bus (src/lbus.c), for runtime modules
 * that sit on top of it (lswarm.c keeps its agent mailboxes here, lworker.c and
 * lstation.c publish lifecycle). Every call is safe from any thread: the bus
 * state is behind one mutex, and a publish off the main thread is queued for
 * the main loop to dispatch.
 */
#ifndef BOGGART_LBUS_H
#define BOGGART_LBUS_H

#include <stddef.h>
#include <stdint.h>

/* Publish to topic subscribers (never to bound queues; see bus_route). */
void bus_emit(const char *topic, const char *data, size_t len);

/* 1 when a live subscriber pattern matches topic: lets a publisher skip
 * building a payload nobody will see. */
int bus_has(const char *topic);

/* Work queues. A queue item carries an opaque 64-bit tag beside its bytes, so a
 * layer above can keep per-item metadata (lswarm keeps the journal row id) in
 * the same FIFO instead of a parallel structure. bus.push from Lua tags 0. */
int bus_qpush(const char *queue, const char *data, size_t len, int64_t tag);
/* Pops the head. 1 and a malloc'd *data the caller frees, or 0 when empty. */
int bus_qpull(const char *queue, char **data, size_t *len, int64_t *tag);
size_t bus_qlen(const char *queue);
/* Drop every queue whose name matches the glob, its items, and every binding
 * that targets one of them. Returns the number of queues dropped. */
int bus_qdrop(const char *queue_glob);

/* Queue bindings: topic -> queue. bus_route pushes a message into every queue
 * bound to the topic (exact name), which is how a pub/sub topic feeds a set of
 * mailboxes. bus_bind returns 1 when added, 0 when it already existed. */
int bus_bind(const char *topic, const char *queue);
int bus_unbind(const char *topic, const char *queue);
/* Calls fn once per queue bound to topic, in bind order, with the bus lock NOT
 * held (fn may push, bind or unbind). Returns how many queues it visited. */
int bus_bound(const char *topic, void (*fn)(const char *queue, void *ud), void *ud);

/* ---- internal: shared by lbus.c and lbus_ipc.c only ---------------------- */
struct lua_State;
struct uv_loop_s;
int  bus__glob(const char *pattern, const char *s);
int  bus__deliver(const char *topic, const char *data, size_t len); /* main thread */
int  bus__qpush_local(const char *queue, const char *data, size_t len, int64_t tag);
int  bus__qpull_local(const char *queue, char **data, size_t *len, int64_t *tag);
int  bus__on_main(void);
void bus__wake(void);  /* run the main-loop drain soon, from any thread */
struct uv_loop_s *bus__attach(struct lua_State *L);

int  ipc__push_hook(const char *queue, const char *data, size_t len);
void ipc__pushed_local(const char *queue);
void ipc__want_hook(const char *queue);
void ipc__pub_hook(const char *topic, const char *data, size_t len); /* main thread */
void ipc__service(void);                                             /* main thread */
int  ipc__l_connect(struct lua_State *L);
int  ipc__l_disconnect(struct lua_State *L);
int  ipc__l_info(struct lua_State *L);

#endif

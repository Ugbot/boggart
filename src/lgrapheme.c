/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/page.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Adaptation: screen-owned slots; release storage at zero references. A shared
 * glyph is copied before append, keeping snapshots/cell copies independent.
 * Up to four scalars live in the slot, which is most clusters there are.
 */
#include "lgrapheme.h"
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#define FEW 4
typedef struct {
  union { uint32_t few[FEW], *many; } u; /* many once capacity is past FEW */
  size_t refs; uint32_t next; uint8_t length, capacity;
} entry;
static uint32_t *scalars(entry *e) { return e->capacity>FEW ? e->u.many : e->u.few; }
struct lgrapheme_pool {
  entry *entries;
  uint32_t capacity, used, free_id;
  size_t live, data_bytes;
};
static bool valid(uint32_t cp) { return cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff); }
lgrapheme_pool *lgrapheme_create(void) { return calloc(1, sizeof(lgrapheme_pool)); }
void lgrapheme_destroy(lgrapheme_pool *p) {
  if (!p) return;
  for (uint32_t i=1;i<=p->used;i++) if (p->entries[i].refs && p->entries[i].capacity>FEW) free(p->entries[i].u.many);
  free(p->entries); free(p);
}
lgrapheme_value lgrapheme_get(const lgrapheme_pool *p, uint32_t id) {
  if (!id || id > p->used || !p->entries[id].refs) return (lgrapheme_value){0};
  return (lgrapheme_value){scalars(&p->entries[id]),p->entries[id].length};
}
bool lgrapheme_retain(lgrapheme_pool *p, uint32_t id) {
  if (!lgrapheme_get(p,id).length || p->entries[id].refs==SIZE_MAX) return false;
  p->entries[id].refs++; return true;
}
void lgrapheme_release(lgrapheme_pool *p, uint32_t id) {
  assert(id && id<=p->used && p->entries[id].refs);
  entry *e=&p->entries[id]; if (--e->refs) return;
  if (e->capacity>FEW) { p->data_bytes-=(size_t)e->capacity*sizeof(uint32_t); free(e->u.many); }
  e->length=e->capacity=0;
  e->next=p->free_id; p->free_id=id; p->live--;
}
static bool reserve(lgrapheme_pool *p) {
  if (p->free_id || p->used+1 < p->capacity) return true;
  uint32_t capacity=p->capacity ? p->capacity*2 : 16;
  if (p->capacity > UINT32_MAX/2 || (size_t)capacity > SIZE_MAX/sizeof(entry)) return false;
  entry *entries=realloc(p->entries,(size_t)capacity*sizeof *entries);
  if (!entries) return false;
  p->entries=entries; p->capacity=capacity; return true;
}
static uint8_t capacity_for(size_t length) {
  unsigned capacity=FEW;
  while (capacity < length) capacity*=2;
  if (capacity > LG_LIMIT) capacity=LG_LIMIT;
  return (uint8_t)capacity;
}
bool lgrapheme_acquire(lgrapheme_pool *p, const uint32_t *cps, size_t length, uint32_t *out) {
  if (!length || !cps || !cps[0]) return false;
  if (length>LG_LIMIT) length=LG_LIMIT;
  for (size_t i=0;i<length;i++) if (!valid(cps[i])) return false;
  entry e={.refs=1,.length=(uint8_t)length,.capacity=capacity_for(length)};
  size_t bytes=e.capacity>FEW ? (size_t)e.capacity*sizeof *cps : 0;
  if (bytes>SIZE_MAX-p->data_bytes || (bytes && !(e.u.many=malloc(bytes)))) return false;
  memcpy(scalars(&e),cps,length*sizeof *cps);
  if (!reserve(p)) { if (bytes) free(e.u.many); return false; }
  uint32_t id=p->free_id;
  if (id) p->free_id=p->entries[id].next; else id=++p->used;
  p->entries[id]=e;
  p->live++; p->data_bytes+=bytes; *out=id; return true;
}
bool lgrapheme_append(lgrapheme_pool *p, uint32_t id, uint32_t cp, uint32_t *out) {
  lgrapheme_value v=lgrapheme_get(p,id);
  if (!v.length || !valid(cp)) return false;
  if (v.length==LG_LIMIT) { if (!lgrapheme_retain(p,id)) return false; *out=id; return true; }
  entry *e=&p->entries[id];
  if (e->refs>1) {
    uint32_t cps[LG_LIMIT]; memcpy(cps,v.codepoints,v.length*sizeof *cps); cps[v.length]=cp;
    return lgrapheme_acquire(p,cps,v.length+1,out);
  }
  if (e->length==e->capacity) {
    uint8_t capacity=capacity_for((size_t)e->length+1);
    bool heap=e->capacity>FEW;
    size_t growth=(size_t)(capacity-(heap ? e->capacity : 0))*sizeof(uint32_t);
    if (growth>SIZE_MAX-p->data_bytes) return false;
    uint32_t *data=realloc(heap ? e->u.many : NULL,(size_t)capacity*sizeof *data); if (!data) return false;
    if (!heap) memcpy(data,e->u.few,sizeof e->u.few);
    e->u.many=data; e->capacity=capacity; p->data_bytes+=growth;
  }
  scalars(e)[e->length++]=cp; e->refs++; *out=id; return true;
}
size_t lgrapheme_refs(const lgrapheme_pool *p, uint32_t id) { return id && id<=p->used ? p->entries[id].refs : 0; }
size_t lgrapheme_count(const lgrapheme_pool *p) { return p->live; }
size_t lgrapheme_bytes(const lgrapheme_pool *p) { return sizeof *p+(size_t)p->capacity*sizeof(entry)+p->data_bytes; }

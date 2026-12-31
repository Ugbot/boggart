/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/page.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/PageList.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/Screen.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Adaptation: portable contiguous row pages, screen-owned style IDs, visible
 * and history pointer rings. Reflow uses shared pools and candidate geometry;
 * tracked selections are separate work.
 */
#include "lpage.h"
#include "lpage_internal.h"
#include "lidmap.h"
#include "lbitmap.h"
#include <stdlib.h>
#include <string.h>
#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define LP_NEON 1
#elif defined(__SSE2__) || defined(_M_X64)
#include <emmintrin.h>
#define LP_SSE2 1
#endif
/* The per-line path is a few dozen instructions; keep the rest out of it. */
#if defined(__GNUC__) || defined(__clang__)
#define LP_HOT static inline __attribute__((always_inline))
#define LP_COLD static __attribute__((noinline))
#elif defined(_MSC_VER)
#define LP_HOT static __forceinline
#define LP_COLD static __declspec(noinline)
#else
#define LP_HOT static inline
#define LP_COLD static
#endif
#define PAGE_ROWS 16
#if defined(_MSC_VER)
static __declspec(thread) uint64_t row_serial;
#else
static _Thread_local uint64_t row_serial;
#endif
typedef struct page page;
/* What a row's cells may hold, so that writing over plain text need not look at
 * them. Both are upper bounds; an emptied row starts again from neither. */
#define ROW_OWNED 1   /* a style or hyperlink */
#define ROW_SPECIAL 2 /* a width other than one, or flags */
#define ROW_CLUSTER 4 /* a grapheme cluster, held by the pool */
typedef struct {
  lpage_row view;
  lpage_cell *cells;
  page *owner;
  /* Cells from used on are default blanks, but those below stale have yet to be
   * written as such: a cleared row is mostly written over before anyone reads
   * it. peek() gives a row as it is; at() and every public accessor settle it. */
  uint16_t used, stale;
  uint8_t slot, kind;
  bool dirty, kept; /* kept is used only during allocation-free transfer */
} row;
LP_COLD row *settle(row *r) {
  lpage_cell *c=r->cells+r->used,*end=r->cells+r->stale;
  for (;c<end;c++) *c=(lpage_cell){0,0,0,1,0,0};
  r->stale=0; return r;
}
LP_HOT void truncate_row(row *r,size_t x) { /* the caller dropped the references */
  if (x>=r->used) return;
  if (r->stale<r->used) r->stale=r->used;
  r->used=(uint16_t)x; if (!x) r->kind=0;
}
/* Before a write that ends at end; the row is settled up to where it starts. */
LP_HOT void row_holds(row *r,size_t end,unsigned kind) {
  if (end>r->used) r->used=(uint16_t)end;
  r->kind|=(uint8_t)kind;
}
LP_HOT unsigned cell_kind(const lpage_cell *c) {
  return (c->style || c->hyperlink ? ROW_OWNED : 0u) | (c->flags || c->width!=1 ? ROW_SPECIAL : 0u)
    | (c->flags & LP_CELL_GRAPHEME ? ROW_CLUSTER : 0u);
}
struct page {
  page *next, *available;
  size_t columns; /* allocated width; a crop may expose fewer columns */
  uint16_t free_bits;
  row rows[PAGE_ROWS];
  lpage_cell cells[];
};
typedef struct {
  lp_capacity capacity; size_t rows;
  lidmap style_refs;
  lidmap grapheme_offsets;
  lbitmap grapheme_bitmap;
  bool styles_dirty, graphemes_dirty;
} logical_page;
struct lpage_screen {
  size_t columns, rows, head, history_limit, history_capacity, history_head, history_count;
  uint64_t serial, serial_end; /* this screen's share of row_serial */
  size_t style_room; /* no page here grows while the live styles fit this */
  row **visible, **history;
  page *pages, *available;
  size_t page_count;
  bool damage_all;
  bool defer_managed; /* unpublished resize geometry rebuilds caches lazily */
  bool style_tracking;
  bool grapheme_tracking;
  const lpage_cell *grapheme_pending;
  lstyle_pool *styles;
  llink_pool *links;
  lgrapheme_pool *graphemes;
  lpage_screen *borrow_source; /* candidate owns only its separately listed pages */
  logical_page *groups;
  size_t group_head, group_count, group_capacity;
};
/* Row revisions are unique across the screens of a thread. A screen draws them
 * in blocks: the thread-local counter is a call per access on some systems. */
LP_COLD void more_serials(lpage_screen *s) {
  s->serial=row_serial; s->serial_end=row_serial+=UINT32_C(1)<<20;
}
LP_HOT void row_changed(lpage_screen *s,row *r) {
  if (s->serial==s->serial_end) more_serials(s);
  r->view.revision=++s->serial; r->dirty=true;
}
static lp_layout_shape group_shape(void) {
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
  return (lp_layout_shape){16384,128,sizeof(void *)};
#else
  return (lp_layout_shape){4096,128,sizeof(void *)};
#endif
}
static logical_page *group_at(const lpage_screen *s,size_t i) {
  return &s->groups[(s->group_head+i)&(s->group_capacity-1)]; /* a power of two, group_reserve */
}
static void group_destroy(logical_page *g) {
  lidmap_free(&g->style_refs); lidmap_free(&g->grapheme_offsets);
  lbitmap_destroy(&g->grapheme_bitmap); memset(g,0,sizeof *g);
}
static void groups_destroy(lpage_screen *s) {
  for (size_t i=0;i<s->group_count;i++) group_destroy(group_at(s,i));
  free(s->groups); s->groups=NULL; s->group_count=s->group_capacity=s->group_head=0;
}
static void styles_dirty(lpage_screen *s) {
  if (s->style_tracking) for (size_t i=0;i<s->group_count;i++) group_at(s,i)->styles_dirty=true;
}
static void graphemes_dirty(lpage_screen *s) {
  if (s->grapheme_tracking) for (size_t i=0;i<s->group_count;i++) group_at(s,i)->graphemes_dirty=true;
}
static bool group_reserve(lpage_screen *s) {
  if (s->group_count<s->group_capacity) return true;
  size_t n=s->group_capacity ? s->group_capacity*2 : 2;
  if (n<s->group_capacity || n>SIZE_MAX/sizeof *s->groups) return false;
  logical_page *groups=calloc(n,sizeof *groups); if (!groups) return false;
  for (size_t i=0;i<s->group_count;i++) groups[i]=*group_at(s,i);
  free(s->groups); s->groups=groups; s->group_capacity=n; s->group_head=0; return true;
}
static bool group_can_append(lpage_screen *s) {
  if (s->group_count) {
    logical_page *last=group_at(s,s->group_count-1);
    if (last->rows<last->capacity.rows) return true;
  }
  return group_reserve(s);
}
static size_t style_limit(uint32_t requested) {
  if (!requested) return 0;
  size_t table=requested; if (table&(table-1)) for (table=1;table<requested;) table*=2;
  size_t items=table*13/16; return items ? items-1 : 0;
}
static void note_room(lpage_screen *s,lp_capacity cap) {
  size_t room=style_limit(cap.styles); if (s->group_count==1 || room<s->style_room) s->style_room=room;
}
static bool group_append(lpage_screen *s) {
  if (!group_can_append(s)) return false;
  logical_page *last=s->group_count ? group_at(s,s->group_count-1) : NULL;
  if (!last || last->rows==last->capacity.rows) {
    lp_capacity cap; if (!lp_capacity_initial(group_shape(),(uint16_t)s->columns,&cap)) return false;
    last=group_at(s,s->group_count++); *last=(logical_page){.capacity=cap}; note_room(s,cap);
  }
  last->rows++; return true;
}
static void group_drop(lpage_screen *s,size_t n) {
  while (n && s->group_count) {
    logical_page *first=group_at(s,0);
    if (n<first->rows) { first->rows-=n; return; }
    n-=first->rows; group_destroy(first);
    s->group_head=(s->group_head+1)&(s->group_capacity-1); s->group_count--;
  }
}
bool lp_row_group(const lpage_screen *s,size_t y,lp_group_span *out) {
  size_t first=0;
  for (size_t i=0;i<s->group_count;i++) {
    const logical_page *g=group_at(s,i);
    if (y-first<g->rows) { if (out) *out=(lp_group_span){g->capacity,first,g->rows}; return true; }
    first+=g->rows;
  }
  return false;
}
/* i < size and at most one lap on, so no division on a per-line path. */
LP_HOT size_t ring(size_t head, size_t i, size_t size) { i += head; return i < size ? i : i - size; }
LP_HOT row *peek(const lpage_screen *s, size_t y) { return s->visible[ring(s->head, y, s->rows)]; }
static row *at(const lpage_screen *s, size_t y) {
  row *r = peek(s, y); return r && r->stale ? settle(r) : r;
}
static row *old_row(const lpage_screen *s, size_t i) {
  row *r = s->history[ring(s->history_head, i, s->history_capacity)]; return r->stale ? settle(r) : r;
}
static void set(lpage_screen *s, size_t y, row *r) { s->visible[ring(s->head, y, s->rows)] = r; }
void lpage_release_cell(lpage_screen *s, lpage_cell cell) {
  if (cell.style) lstyle_release(s->styles, cell.style);
  if (cell.hyperlink) llink_release(s->links, cell.hyperlink);
  if (cell.flags & LP_CELL_GRAPHEME) lgrapheme_release(s->graphemes, cell.codepoint);
}
static void release_cells(lpage_screen *s,const row *r,size_t x,size_t end);
static void blank_row(lpage_screen *s,row *r) {
  truncate_row(r,0);
  r->view.columns=s->columns; r->view.wrapped=r->view.continued=false; r->view.mark=LP_MARK_NONE; row_changed(s,r); r->kept=false;
}
static row *new_row_capacity(lpage_screen *s,size_t capacity) {
  page **available=&s->available;
  if (capacity) while (*available && (*available)->columns!=capacity) available=&(*available)->available;
  page *p = *available;
  if (!p) {
    size_t columns=capacity ? capacity : s->columns;
    size_t bytes = sizeof *p + PAGE_ROWS * columns * sizeof(lpage_cell);
    p = malloc(bytes);
    if (!p) return NULL;
    memset(p, 0, sizeof *p); /* the cells are written when their row is taken */
    p->columns=columns;
    p->free_bits = UINT16_MAX;
    for (unsigned slot = 0; slot < PAGE_ROWS; slot++) {
      row *r = &p->rows[slot];
      r->cells = &p->cells[slot * columns];
      r->view.cells = r->cells; r->view.columns = s->columns;
      r->owner = p; r->slot = (uint8_t)slot; r->used = (uint16_t)columns;
    }
    p->next = s->pages; s->pages = p; *available = p; s->page_count++;
  }
  unsigned slot = 0;
  while (!(p->free_bits & (1u << slot))) slot++;
  p->free_bits = (uint16_t)(p->free_bits & ~(1u << slot));
  if (!p->free_bits) *available = p->available;
  row *r = &p->rows[slot];
  blank_row(s,r);
  return r;
}
static row *new_row(lpage_screen *s) { return new_row_capacity(s,0); }
static void free_row(lpage_screen *s, row *r) {
  release_cells(s, r, 0, r->used);
  r->kind = 0;
  page *p = r->owner;
  if (!p->free_bits) { p->available = s->available; s->available = p; }
  p->free_bits = (uint16_t)(p->free_bits | (1u << r->slot));
}
lpage_screen *lpage_create(size_t columns, size_t rows, size_t history_limit) {
  if (!columns || !rows || columns > 4096 || rows > 4096 || history_limit > SIZE_MAX / sizeof(row *)) return NULL;
  lpage_screen *s = calloc(1, sizeof *s);
  if (!s) return NULL;
  s->columns = columns; s->rows = rows; s->history_limit = history_limit;
  s->styles = lstyle_create(); s->visible = calloc(rows, sizeof *s->visible);
  s->links = llink_create(); s->graphemes = lgrapheme_create();
  if (!s->styles || !s->links || !s->graphemes || !s->visible) { lpage_destroy(s); return NULL; }
  for (size_t y = 0; y < rows; y++) {
    if (!(s->visible[y] = new_row(s)) || !group_append(s)) { lpage_destroy(s); return NULL; }
  }
  s->damage_all = true;
  return s;
}
void lpage_destroy(lpage_screen *s) {
  if (!s) return;
  page *p = s->pages;
  while (p) { page *next = p->next; free(p); p = next; }
  free(s->visible); free(s->history); groups_destroy(s); lstyle_destroy(s->styles); llink_destroy(s->links); lgrapheme_destroy(s->graphemes); free(s);
}
/* Unlike whole-screen destruction, retiring geometry must release each live
 * cell because the pools survive. Unused page slots own no references. */
static void geometry_free(lpage_screen *s) {
  page *p=s->pages;
  while (p) {
    page *next=p->next;
    for (unsigned slot=0;slot<PAGE_ROWS;slot++) if (!(p->free_bits & (1u<<slot)))
      release_cells(s,&p->rows[slot],0,p->rows[slot].used);
    free(p); p=next;
  }
  free(s->visible); free(s->history); groups_destroy(s);
}
lpage_screen *lp_geometry_new(const lpage_screen *source,size_t columns,size_t rows) {
  if (!columns || !rows || columns>4096 || rows>4096) return NULL;
  lpage_screen *s=calloc(1,sizeof *s); if (!s) return NULL;
  s->columns=columns; s->rows=rows; s->history_limit=source->history_limit;
  s->defer_managed=true;
  s->styles=source->styles; s->links=source->links; s->graphemes=source->graphemes;
  s->visible=calloc(rows,sizeof *s->visible);
  if (!s->visible) { free(s); return NULL; }
  s->damage_all=true; return s;
}
bool lp_geometry_row(lpage_screen *s,size_t y,size_t capacity) {
  if (y>=s->rows || (capacity && (capacity<s->columns || capacity>4096))) return false;
  row *old=at(s,y);
  if (old && (!capacity || old->owner->columns==capacity)) return true;
  if (!old && !group_can_append(s)) return false;
  row *r=new_row_capacity(s,capacity); if (!r) return false;
  if (!old && !group_append(s)) { free_row(s,r); return false; }
  if (old) free_row(s,old);
  set(s,y,r); return true;
}
static row *absolute_row(const lpage_screen *s,size_t y) {
  return y<s->history_count ? old_row(s,y) : at(s,y-s->history_count);
}
static bool style_grow(lp_capacity *cap,size_t count,size_t rows) {
  while (count>style_limit(cap->styles)) {
    lp_capacity next;
    /* A set rejects the pending unique style before increasing capacity. */
    if (!lp_capacity_grow(group_shape(),*cap,LP_GROW_STYLES,(uint32_t)(count-1),(uint16_t)rows,&next)) return false;
    *cap=next;
  }
  return true;
}
static bool style_map_add(lidmap *map,uint32_t id) {
  if (!id) return true;
  uint32_t *refs=lidmap_value(map,id);
  if (refs) { if (*refs==UINT32_MAX) return false; (*refs)++; return true; }
  return lidmap_insert(map,id,1);
}
/* Whether g's per-style counts are current and must follow a write. */
static bool style_counted(const logical_page *g) { return g->style_refs.capacity && !g->styles_dirty; }
static bool style_prepare(lpage_screen *s,logical_page *g,size_t first,uint32_t incoming,uint32_t **refs_out) {
  *refs_out=NULL;
  bool rebuild=!style_counted(g);
  /* The counts only serve to grow the page when its distinct styles pass the
   * SDK's limit. It cannot hold more than the screen has alive, so while those
   * fit there is nothing to count: the page stays uncounted (style_counted). */
  if (rebuild && lstyle_count(s->styles)-1<=style_limit(g->capacity.styles)) return true;
  uint32_t *existing=incoming && g->style_refs.capacity ? lidmap_value(&g->style_refs,incoming) : NULL;
  bool fresh=incoming && !existing;
  if (!rebuild && !fresh) { *refs_out=existing; return true; }
  lp_capacity cap=g->capacity;
  if (!rebuild && !style_grow(&cap,g->style_refs.count+1,g->rows)) return false;
  if (!rebuild && cap.styles==g->capacity.styles) return true;
  uint32_t hint=cap.styles ? cap.styles : 16;
  for (;;) {
    /* Venus doubles its hint before rounding. The SDK's 13/16 item limit
     * fits the Swiss map's 7/8 limit at the same bucket count. */
    uint32_t buckets=16; while (buckets<hint) buckets*=2;
    lidmap candidate={0}; if (!lidmap_init(&candidate,buckets/2)) return false;
    bool ok=true;
    for (size_t y=first;y<first+g->rows && ok;y++) {
      row *r=absolute_row(s,y); if (!(r->kind&ROW_OWNED)) continue;
      for (size_t x=0;x<r->used && ok;x++) ok=style_map_add(&candidate,r->cells[x].style);
    }
    bool pending=incoming && !lidmap_find(&candidate,incoming,NULL);
    size_t count=candidate.count+(pending ? 1 : 0);
    if (ok && !style_grow(&cap,count,g->rows)) { lidmap_free(&candidate); return false; }
    if (ok && hint>=cap.styles) {
      if (g->capacity.styles!=cap.styles && g->grapheme_bitmap.chunk_bytes) g->graphemes_dirty=true;
      lidmap_free(&g->style_refs); g->style_refs=candidate; g->capacity=cap; g->styles_dirty=false; s->style_tracking=true;
      *refs_out=incoming ? lidmap_value(&g->style_refs,incoming) : NULL; return true;
    }
    lidmap_free(&candidate);
    if (hint>=65536) return false;
    hint=cap.styles>hint ? cap.styles : hint*2;
  }
}
/* Pages hold every row, history first; writes land near the end. */
static logical_page *style_group(lpage_screen *s,size_t y,size_t *first_out) {
  size_t first=s->history_count+s->rows;
  if (y>=first) return NULL;
  for (size_t i=s->group_count;i--;) {
    logical_page *g=group_at(s,i);
    first-=g->rows;
    if (y>=first) { *first_out=first; return g; }
  }
  return NULL;
}
/* Which page holds a row known only by address: a visible one or the oldest
 * history row, unless a resize is at work. */
static logical_page *row_group(lpage_screen *s,const row *r) {
  size_t first;
  if (s->history_count && absolute_row(s,0)==r) return group_at(s,0);
  for (size_t y=0;y<s->rows;y++) if (at(s,y)==r) return style_group(s,s->history_count+y,&first);
  for (size_t y=0;y<s->history_count;y++) if (absolute_row(s,y)==r) return style_group(s,y,&first);
  return NULL;
}
static void styles_dirty_row(lpage_screen *s,const row *r) {
  if (!s->style_tracking || s->defer_managed) return;
  logical_page *g=row_group(s,r);
  /* A newly allocated padding row joins its destination after fill. */
  if (g) g->styles_dirty=true; else styles_dirty(s);
}
static void graphemes_dirty_row(lpage_screen *s,const row *r) {
  if (!s->grapheme_tracking || s->defer_managed) return;
  logical_page *g=row_group(s,r);
  if (g) g->graphemes_dirty=true; else graphemes_dirty(s);
}
static uint32_t grapheme_cell_bytes(const lpage_screen *s,const lpage_cell *cell) {
  if (!(cell->flags&LP_CELL_GRAPHEME)) return 0;
  lgrapheme_value v=lgrapheme_get(s->graphemes,cell->codepoint);
  return v.length>1 ? (uint32_t)(v.length-1)*4 : 0;
}
static uint64_t grapheme_key(const lpage_cell *cell) { return (uint64_t)(uintptr_t)cell; }
static bool grapheme_rebuild(lpage_screen *s,logical_page *g,size_t first,lp_capacity cap) {
  /* Staged metadata only: payloads remain owned by the shared GP pool.
   * Moving/erasing cells invalidates pointer keys; the next append reconciles
   * them. Resize preparation must never reconcile published source caches. */
  size_t count=0;
  for (size_t y=first;y<first+g->rows;y++) {
    row *r=absolute_row(s,y); if (!(r->kind&ROW_CLUSTER)) continue;
    for (size_t x=0;x<r->used;x++) if (grapheme_cell_bytes(s,&r->cells[x])) count++;
  }
  if (count>=UINT32_C(1073741824)) return false;
  for (;;) {
    lbitmap bitmap={0}; lidmap offsets={0};
    if (!lbitmap_init(&bitmap,cap.grapheme_bytes,16)) return false;
    if (!lidmap_init(&offsets,(uint32_t)(count ? count+1 : 8))) { lbitmap_destroy(&bitmap); return false; }
    bool ok=true;
    for (size_t y=first;y<first+g->rows && ok;y++) {
      row *r=absolute_row(s,y); if (!(r->kind&ROW_CLUSTER)) continue;
      for (size_t x=0;x<r->used && ok;x++) {
        uint32_t bytes=grapheme_cell_bytes(s,&r->cells[x]),offset;
        if (bytes) ok=lbitmap_alloc(&bitmap,bytes,&offset)
          && lidmap_insert(&offsets,grapheme_key(&r->cells[x]),offset);
      }
    }
    uint64_t used=lbitmap_used(&bitmap);
    if (ok) {
      lbitmap_destroy(&g->grapheme_bitmap); lidmap_free(&g->grapheme_offsets);
      g->grapheme_bitmap=bitmap; g->grapheme_offsets=offsets; g->capacity=cap;
      g->graphemes_dirty=false; s->grapheme_tracking=true; return true;
    }
    lbitmap_destroy(&bitmap); lidmap_free(&offsets);
    lp_capacity grown;
    if (used>UINT32_MAX || !lp_capacity_grow(group_shape(),cap,LP_GROW_GRAPHEMES,(uint32_t)used,(uint16_t)g->rows,&grown)) return false;
    cap=grown;
  }
}
static bool grapheme_map_room(lidmap *map) {
  if (map->count<map->capacity*7/8) return true;
  lidmap grown={0}; if (!lidmap_init(&grown,map->capacity)) return false;
  for (size_t i=0;i<map->capacity;i++) if (map->ctrl[i]<128) {
    if (!lidmap_insert(&grown,map->keys[i],map->values[i])) { lidmap_free(&grown); return false; }
  }
  lidmap_free(map); *map=grown; return true;
}
typedef struct {
  logical_page *group;
  uint64_t key;
  uint32_t old_offset,old_bytes,new_offset,new_bytes;
  bool allocated;
} grapheme_reservation;
static bool grapheme_reserve(lpage_screen *s,size_t y,size_t x,uint32_t old_bytes,uint32_t new_bytes,
                             grapheme_reservation *out) {
  memset(out,0,sizeof *out);
  if (s->defer_managed) return true;
  size_t first; logical_page *g=style_group(s,s->history_count+y,&first);
  if (!g) return false;
  if ((!g->grapheme_bitmap.chunk_bytes || g->graphemes_dirty)
    && !grapheme_rebuild(s,g,first,g->capacity)) return false;
  uint64_t key=grapheme_key(&at(s,y)->cells[x]);
  uint32_t old_offset=0;
  if (old_bytes && !lidmap_find(&g->grapheme_offsets,key,&old_offset)) return false;
  if ((old_bytes+15)/16==(new_bytes+15)/16) {
    *out=(grapheme_reservation){g,key,old_offset,old_bytes,old_offset,new_bytes,false}; return true;
  }
  uint32_t offset;
  while (!lbitmap_alloc(&g->grapheme_bitmap,new_bytes,&offset)) {
    uint64_t used=lbitmap_used(&g->grapheme_bitmap); lp_capacity grown;
    if (used>UINT32_MAX || !lp_capacity_grow(group_shape(),g->capacity,LP_GROW_GRAPHEMES,(uint32_t)used,(uint16_t)g->rows,&grown)
      || !grapheme_rebuild(s,g,first,grown)) return false;
    if (old_bytes && !lidmap_find(&g->grapheme_offsets,key,&old_offset)) return false;
  }
  if (!old_bytes && !grapheme_map_room(&g->grapheme_offsets)) {
    (void)lbitmap_free(&g->grapheme_bitmap,offset,new_bytes); return false;
  }
  *out=(grapheme_reservation){g,key,old_offset,old_bytes,offset,new_bytes,true}; return true;
}
static void grapheme_finish(grapheme_reservation *r,bool commit) {
  if (!r->group) return;
  logical_page *g=r->group;
  if (!commit) {
    if (r->allocated) (void)lbitmap_free(&g->grapheme_bitmap,r->new_offset,r->new_bytes);
    g->graphemes_dirty=true; return;
  }
  if (!r->allocated) return;
  if (r->old_bytes && !lbitmap_free(&g->grapheme_bitmap,r->old_offset,r->old_bytes)) g->graphemes_dirty=true;
  /* Reservation ensured map room before publishing the cell. If metadata
   * ever becomes inconsistent, retain the payload and reconcile on append. */
  if (!lidmap_insert(&g->grapheme_offsets,r->key,r->new_offset)) g->graphemes_dirty=true;
}
static void style_remove(lidmap *map,uint32_t id,uint32_t n) {
  if (!id) return;
  uint32_t *refs=lidmap_value(map,id);
  if (refs && *refs>n) *refs-=n; else (void)lidmap_erase(map,id);
}
static row *next_free_row(page **p,unsigned *slot) {
  while (*p) {
    while (*slot<PAGE_ROWS) {
      unsigned index=(*slot)++;
      if ((*p)->free_bits&(1u<<index)) return &(*p)->rows[index];
    }
    *p=(*p)->next; *slot=0;
  }
  return NULL;
}
lpage_screen *lp_geometry_height(lpage_screen *source,size_t rows,size_t end,size_t padding) {
  if (end>source->history_count+source->rows || padding>SIZE_MAX-end || end+padding<rows) return NULL;
  lpage_screen *s=lp_geometry_new(source,source->columns,rows); if (!s) return NULL;
  s->borrow_source=source;
  size_t count=end+padding,history=count-rows;
  if (history>s->history_limit) history=s->history_limit;
  s->history_count=s->history_capacity=history;
  if (history && !(s->history=calloc(history,sizeof *s->history))) goto fail;
  size_t start=count-rows-history;
  page *unused=source->pages; unsigned slot=0;
  for (size_t i=0;i<history+rows;i++) {
    size_t index=start+i;
    row *r=index<end ? absolute_row(source,index) : next_free_row(&unused,&slot);
    if (!r) r=new_row(s);
    if (!r) goto fail;
    if (i<history) s->history[i]=r; else s->visible[i-history]=r;
  }
  if (!lp_geometry_crop_groups(s,source,end,padding)) goto fail;
  return s;
fail:
  lp_geometry_destroy(s); return NULL;
}
size_t lp_row_capacity(const lpage_screen *s,size_t y) {
  lp_group_span g; return lp_row_group(s,y,&g) ? g.capacity.cols : absolute_row(s,y)->owner->columns;
}
bool lp_row_page_has_head(const lpage_screen *s,size_t y) {
  lp_group_span g; if (!lp_row_group(s,y,&g)) return false;
  for (size_t i=g.first;i<g.first+g.rows;i++)
    if (absolute_row(s,i)->cells[s->columns-1].flags&LP_CELL_WIDE_HEAD) return true;
  return false;
}
bool lp_geometry_crop_groups(lpage_screen *dst,const lpage_screen *src,size_t end,size_t padding) {
  for (size_t i=0;i<dst->group_count;i++) group_destroy(group_at(dst,i));
  dst->group_head=dst->group_count=0;
  size_t first=0;
  for (size_t i=0;i<src->group_count && first<end;i++) {
    const logical_page *source=group_at(src,i); lp_capacity cap=source->capacity;
    size_t n=source->rows<end-first ? source->rows : end-first;
    bool rebuild=dst->columns>src->columns && (dst->columns>cap.cols || lp_row_page_has_head(src,first));
    if (rebuild) {
      if (!lp_capacity_adjust(group_shape(),cap,(uint16_t)dst->columns,&cap)) {
        cap.cols=(uint16_t)dst->columns; cap.rows=(uint16_t)(source->rows<cap.rows ? source->rows : cap.rows);
      }
      if (dst->group_count) {
        logical_page *previous=group_at(dst,dst->group_count-1);
        size_t available=previous->capacity.rows-previous->rows,take=n<available ? n : available;
        previous->rows+=take; n-=take;
      }
    }
    while (n) {
      if (!group_reserve(dst)) return false;
      size_t take=n<cap.rows ? n : cap.rows;
      *group_at(dst,dst->group_count++)=(logical_page){.capacity=cap,.rows=take}; n-=take; note_room(dst,cap);
    }
    first+=source->rows;
  }
  for (size_t i=0;i<padding;i++) if (!group_append(dst)) return false;
  size_t total=end+padding,retained=dst->history_count+dst->rows;
  if (total>retained) group_drop(dst,total-retained);
  return true;
}
void lp_geometry_destroy(lpage_screen *s) { if (s) { geometry_free(s); free(s); } }
void lp_geometry_replace(lpage_screen *s,lpage_screen *geometry) {
  if (geometry->borrow_source==s) {
    /* No source metadata changes until both screen plans have succeeded. */
    page **tail=&geometry->pages;
    while (*tail) tail=&(*tail)->next;
    *tail=s->pages; geometry->page_count+=s->page_count;
    for (size_t y=0;y<geometry->history_count;y++) geometry->history[y]->kept=true;
    for (size_t y=0;y<geometry->rows;y++) at(geometry,y)->kept=true;
    for (page *p=geometry->pages;p;p=p->next) for (unsigned slot=0;slot<PAGE_ROWS;slot++) {
        row *r=&p->rows[slot];
        if (r->kept) {
          if (p->free_bits&(1u<<slot)) {
            /* Reserved source slots own no holds, even if stale cell flags
             * remain. Initialize only now, after preparation has succeeded. */
            p->free_bits=(uint16_t)(p->free_bits&~(1u<<slot)); blank_row(geometry,r);
          }
          r->kept=false;
        } else if (!(p->free_bits&(1u<<slot))) free_row(geometry,r);
    }
    lp_geometry_trim(geometry);
    free(s->visible); free(s->history); groups_destroy(s); geometry->borrow_source=NULL;
  } else geometry_free(s);
  geometry->defer_managed=false; *s=*geometry; free(geometry);
}
size_t lpage_columns(const lpage_screen *s) { return s->columns; }
size_t lpage_rows(const lpage_screen *s) { return s->rows; }
lstyle_pool *lpage_styles(lpage_screen *s) { return s->styles; }
llink_pool *lpage_links(lpage_screen *s) { return s->links; }
lgrapheme_pool *lpage_graphemes(lpage_screen *s) { return s->graphemes; }
lgrapheme_value lpage_grapheme(const lpage_screen *s, const lpage_cell *cell) {
  if (!cell) return (lgrapheme_value){0};
  if (cell->flags & LP_CELL_GRAPHEME) return lgrapheme_get(s->graphemes, cell->codepoint);
  return cell->codepoint ? (lgrapheme_value){&cell->codepoint,1} : (lgrapheme_value){0};
}
uint32_t lpage_codepoint(const lpage_screen *s, const lpage_cell *cell) {
  lgrapheme_value v=lpage_grapheme(s,cell); return v.length ? v.codepoints[0] : 0;
}
const llink_value *lpage_link(const lpage_screen *s, uint32_t id) { return llink_get(s->links, id); }
const lpage_row *lpage_visible(const lpage_screen *s, size_t y) { return y < s->rows ? &at(s, y)->view : NULL; }
const lpage_cell *lpage_get(const lpage_screen *s, size_t y, size_t x) {
  return y < s->rows && x < s->columns ? &at(s, y)->cells[x] : NULL;
}
static bool fill(lpage_screen *s, row *r, size_t x, size_t n, uint32_t style, bool release_old);
/* history: whether row 0's predecessor in scrollback counts. A print does
 * not reach into history: Ghostty's printCell repairs the spacer head only
 * for cursor.y > 0, so overwriting the top row's continuation leaves the
 * scrolled-off row as it was (BMUX-23 differential corpus). Erase and edit
 * keep the reach the resize work relies on. */
static bool clear_previous_head(lpage_screen *s,size_t y,uint32_t style,bool history) {
  /* The head may stand for a glyph that has moved away since (Ghostty's
   * splitCellBoundary). */
  if (!at(s,y)->view.continued) return true;
  row *previous=y ? at(s,y-1) : history && s->history_count
    ? old_row(s,s->history_count-1) : NULL;
  if (previous && (previous->cells[s->columns-1].flags&LP_CELL_WIDE_HEAD))
    return fill(s,previous,s->columns-1,1,style,true);
  return true;
}
static bool break_pair(lpage_screen *s, row *r,size_t x, uint32_t style) {
  bool tail = r->cells[x].flags & LP_CELL_WIDE_TAIL;
  if (!tail && r->cells[x].width != 2) return true;
  bool ok = fill(s, r, tail ? x - 1 : x, 2, style, true);
  settle(r); return ok; /* the caller goes on to read these cells */
}
bool lpage_retain_cell(lpage_screen *s, lpage_cell cell) {
  /* ID 0 is immortal; keep default-cell writes out of the style pool. */
  if (cell.style && !lstyle_retain(s->styles, cell.style)) return false;
  if (cell.hyperlink && !llink_retain(s->links, cell.hyperlink)) {
    if (cell.style) lstyle_release(s->styles, cell.style);
    return false;
  }
  if ((cell.flags & LP_CELL_GRAPHEME) && !lgrapheme_retain(s->graphemes,cell.codepoint)) {
    lstyle_release(s->styles,cell.style);
    if (cell.hyperlink) llink_release(s->links,cell.hyperlink);
    return false;
  }
  return true;
}
static bool put_cell(lpage_screen *s, size_t y, size_t x, lpage_cell cell,bool repair_head,uint32_t blank) {
  if (y >= s->rows || x >= s->columns || cell.width < 1 || cell.width > 2
      || (cell.flags & ~(LP_CELL_PROTECTED | LP_CELL_WIDE_HEAD | LP_CELL_GRAPHEME))
      || (cell.width == 2 && x + 1 == s->columns)) return false;
  row *r = at(s, y);
  if ((cell.flags & LP_CELL_WIDE_HEAD) && (cell.width != 1 || cell.codepoint || x + 1 != s->columns || !r->view.wrapped)) return false;
  if (!lpage_retain_cell(s, cell)) return false;
  lpage_cell tail={0,cell.style,cell.hyperlink,0,LP_CELL_WIDE_TAIL | (cell.flags & LP_CELL_PROTECTED),0};
  if (cell.width == 2 && !lpage_retain_cell(s, tail)) { lpage_release_cell(s, cell); return false; }
  bool managed=!s->defer_managed && (cell.style || (s->style_tracking && (r->cells[x].style || (cell.width==2 && r->cells[x+1].style))));
  bool same_styles=!managed || (cell.style==r->cells[x].style && (cell.width!=2 || cell.style==r->cells[x+1].style));
  if (managed && !same_styles && cell.style && (r->cells[x].width==2 || (r->cells[x].flags&LP_CELL_WIDE_TAIL)
    || (cell.width==2 && (r->cells[x+1].width==2 || (r->cells[x+1].flags&LP_CELL_WIDE_TAIL))))) {
    /* Reserve the new unique style while the old wide glyph still exists.
     * Pair repair can retire its last refs before the replacement is written. */
    size_t first; uint32_t *ignored;
    logical_page *before=style_group(s,s->history_count+y,&first);
    if (!before || !style_prepare(s,before,first,cell.style,&ignored)) {
      lpage_release_cell(s,cell); if (cell.width==2) lpage_release_cell(s,tail); return false;
    }
  }
  /* Ghostty's writeCell decides from the cell under the cursor alone: a wide
   * head overwritten by anything narrower, or a tail overwritten at all,
   * near the left edge (x <= 1) drops the previous row's spacer head; a wide
   * glyph over a wide glyph keeps it. The spacer itself only loses its flag,
   * keeping its style. (BMUX-23 differential fuzz.) */
  bool unhead = repair_head && y && x <= 1
    && ((r->cells[x].width == 2 && cell.width != 2) || (r->cells[x].flags & LP_CELL_WIDE_TAIL)
        || (cell.width == 2 && x == 0 && r->cells[1].width == 2));
  if (unhead) {
    row *previous = at(s, y - 1);
    if (previous->cells[s->columns - 1].flags & LP_CELL_WIDE_HEAD) {
      previous->cells[s->columns - 1].flags &= (uint8_t)~LP_CELL_WIDE_HEAD; row_changed(s,previous);
    }
  }
  if (!break_pair(s, r, x, blank) || (cell.width == 2 && !break_pair(s, r, x + 1, blank))) {
    lpage_release_cell(s, cell); if (cell.width == 2) lpage_release_cell(s, tail); return false;
  }
  logical_page *g=NULL;
  if (managed && !same_styles) {
    size_t first; uint32_t *incoming_refs=NULL;
    g=style_group(s,s->history_count+y,&first);
    if (!g || !style_prepare(s,g,first,cell.style,&incoming_refs)) {
      lpage_release_cell(s,cell); if (cell.width==2) lpage_release_cell(s,tail); return false;
    }
    if (!style_counted(g)) {
      /* nothing to count, style_prepare */
    } else if (incoming_refs) {
      if (*incoming_refs>UINT32_MAX-cell.width) {
        lpage_release_cell(s,cell); if (cell.width==2) lpage_release_cell(s,tail); return false;
      }
      *incoming_refs+=cell.width;
    } else {
      if (!style_map_add(&g->style_refs,cell.style)) {
        lpage_release_cell(s,cell); if (cell.width==2) lpage_release_cell(s,tail); return false;
      }
      if (cell.width==2 && !style_map_add(&g->style_refs,cell.style)) {
        style_remove(&g->style_refs,cell.style,1); lpage_release_cell(s,cell); lpage_release_cell(s,tail); return false;
      }
    }
    if (style_counted(g)) {
      style_remove(&g->style_refs,r->cells[x].style,1);
      if (cell.width==2) style_remove(&g->style_refs,r->cells[x+1].style,1);
    }
  }
  if (!s->defer_managed && (&r->cells[x]!=s->grapheme_pending)
    && ((cell.flags|r->cells[x].flags)&LP_CELL_GRAPHEME)) graphemes_dirty_row(s,r);
  if (cell.width==2 && (r->cells[x+1].flags&LP_CELL_GRAPHEME)) graphemes_dirty_row(s,r);
  row_holds(r,x+cell.width,cell_kind(&cell));
  lpage_release_cell(s, r->cells[x]); r->cells[x] = cell; row_changed(s,r);
  if (cell.width == 2) {
    lpage_release_cell(s, r->cells[x + 1]);
    r->cells[x + 1] = tail;
  }
  return true;
}
/* Move n cells of page counts from the styles they have to style; put_cell's
 * bookkeeping for a run. */
static bool restyle(lpage_screen *s,size_t y,const lpage_cell *cells,size_t n,uint32_t style) {
  uint32_t changed=0;
  for (size_t i=0;i<n;i++) changed+=cells[i].style!=style;
  if (!changed) return true;
  size_t first; uint32_t *refs=NULL;
  logical_page *g=style_group(s,s->history_count+y,&first);
  if (!g || !style_prepare(s,g,first,style,&refs)) return false;
  if (!style_counted(g)) return true;
  if (style) {
    if (!refs) {
      if (!lidmap_insert(&g->style_refs,style,changed)) return false;
    } else if (*refs>UINT32_MAX-changed) return false;
    else *refs+=changed;
  }
  for (size_t i=0;i<n;) {
    size_t from=i; uint32_t old=cells[i].style;
    while (i<n && cells[i].style==old) i++;
    if (old!=style) style_remove(&g->style_refs,old,(uint32_t)(i-from));
  }
  return true;
}
/* How many of the n cells at x can be replaced by dropping their references and
 * nothing else. A spacer head or a protected cell is one of them; half of a
 * wide glyph or a cluster is not, and takes put_cell. */
static size_t replaceable(const row *r,size_t x,size_t n) {
  if (!(r->kind&ROW_SPECIAL)) return n;
  size_t i=x,end=x+n<r->used ? x+n : r->used; const lpage_cell *c=r->cells;
  while (i<end && c[i].width==1 && !(c[i].flags&(LP_CELL_WIDE_TAIL|LP_CELL_GRAPHEME))) i++;
  return i<end ? i-x : n;
}
/* Move the references of n replaceable cells to n of cell's look. */
LP_COLD bool exchange(lpage_screen *s,row *r,size_t y,size_t x,size_t n,const lpage_cell *cell) {
  if (cell->style && !lstyle_retain_many(s->styles,cell->style,n)) return false;
  if (cell->hyperlink && !llink_retain_many(s->links,cell->hyperlink,n)) {
    lstyle_release_many(s->styles,cell->style,n); return false;
  }
  /* Untracked pages stay so while every live style fits one (style_prepare). */
  if (!s->defer_managed && (s->style_tracking ? cell->style || r->kind&ROW_OWNED
      : cell->style && lstyle_count(s->styles)-1>s->style_room) && !restyle(s,y,at(s,y)->cells+x,n,cell->style)) {
    lstyle_release_many(s->styles,cell->style,n); llink_release_many(s->links,cell->hyperlink,n); return false;
  }
  release_cells(s,r,x,x+n);
  return true;
}
/* Ready n replaceable cells at x for a look, but for the store itself. */
LP_HOT bool prepare(lpage_screen *s,row *r,size_t y,size_t x,size_t n,const lpage_cell *look,unsigned kind) {
  /* No unwritten cell may be left below the new extent. */
  if (r->stale && x>r->used) settle(r);
  if ((r->kind|kind)&ROW_OWNED && !exchange(s,r,y,x,n,look)) return false;
  row_holds(r,x+n,kind); row_changed(s,r); return true;
}
#ifdef LP_NEON
LP_HOT void store4(lpage_cell *out,uint32x4_t text,uint32x4_t style,uint64x2_t rest) {
  uint64x2_t a=vreinterpretq_u64_u32(vzip1q_u32(text,style)),b=vreinterpretq_u64_u32(vzip2q_u32(text,style));
  uint64_t *to=(uint64_t *)(void *)out;
  vst1q_u64(to,vzip1q_u64(a,rest)); vst1q_u64(to+2,vzip2q_u64(a,rest));
  vst1q_u64(to+4,vzip1q_u64(b,rest)); vst1q_u64(to+6,vzip2q_u64(b,rest));
}
LP_HOT void store8(lpage_cell *out,const uint8_t *text,uint32x4_t style,uint64x2_t rest) {
  uint16x8_t t=vmovl_u8(vld1_u8(text));
  store4(out,vmovl_u16(vget_low_u16(t)),style,rest); store4(out+4,vmovl_u16(vget_high_u16(t)),style,rest);
}
#elif defined(LP_SSE2)
LP_HOT void store4(lpage_cell *out,__m128i text,__m128i style,__m128i rest) {
  __m128i a=_mm_unpacklo_epi32(text,style),b=_mm_unpackhi_epi32(text,style),*to=(__m128i *)(void *)out;
  _mm_storeu_si128(to,_mm_unpacklo_epi64(a,rest)); _mm_storeu_si128(to+1,_mm_unpackhi_epi64(a,rest));
  _mm_storeu_si128(to+2,_mm_unpacklo_epi64(b,rest)); _mm_storeu_si128(to+3,_mm_unpackhi_epi64(b,rest));
}
LP_HOT void store8(lpage_cell *out,const uint8_t *text,__m128i style,__m128i rest) {
  const __m128i zero=_mm_setzero_si128();
  __m128i t=_mm_unpacklo_epi8(_mm_loadl_epi64((const __m128i *)(const void *)text),zero);
  store4(out,_mm_unpacklo_epi16(t,zero),style,rest); store4(out+4,_mm_unpackhi_epi16(t,zero),style,rest);
}
#endif
/* Eight cells a step where the CPU has the registers; the last step of a longer
 * run overlaps the one before. */
LP_HOT void store_text(lpage_cell *out,const uint8_t *text,size_t n,const lpage_cell *cell) {
  size_t i=0; const uint32_t style=cell->style,link=cell->hyperlink; const uint8_t flags=cell->flags;
#if defined(LP_NEON) || defined(LP_SSE2)
  if (n>=8) {
    /* The last eight bytes of a cell, as memory holds them. */
    const lpage_cell pattern={0,style,link,1,flags,0}; uint64_t half;
    memcpy(&half,&pattern.hyperlink,sizeof half);
#ifdef LP_NEON
    const uint32x4_t styles=vdupq_n_u32(style); const uint64x2_t rest=vdupq_n_u64(half);
#else
    const __m128i styles=_mm_set1_epi32((int)style),rest=_mm_set1_epi64x((long long)half);
#endif
    for (;i+8<=n;i+=8) store8(out+i,text+i,styles,rest);
    if (i<n) store8(out+n-8,text+n-8,styles,rest);
    return;
  }
#endif
  for (;i<n;i++) out[i]=(lpage_cell){text[i],style,link,1,flags,0};
}
bool lpage_put_text(lpage_screen *s,size_t y,size_t x,const uint8_t *text,size_t n,const lpage_cell *cell,size_t *written) {
  *written=0;
  if (y>=s->rows || x>s->columns || n>s->columns-x || cell->width!=1 || cell->flags&~LP_CELL_PROTECTED) return false;
  row *r=peek(s,y); n=replaceable(r,x,n);
  if (!n) return true;
  if (!prepare(s,r,y,x,n,cell,cell_kind(cell))) return false;
  store_text(r->cells+x,text,n,cell);
  *written=n; return true;
}
bool lpage_put_cells(lpage_screen *s,size_t y,size_t x,const lpage_cell *cells,size_t n,size_t *written) {
  *written=0;
  if (y>=s->rows || !n || x>s->columns || n>s->columns-x) return false;
  row *r=peek(s,y); n=replaceable(r,x,n);
  if (n && cells[n-1].width==2) n--;
  if (!n) return true;
  unsigned kind=0; for (size_t i=0;i<n;i++) kind|=cell_kind(&cells[i]);
  if (!prepare(s,r,y,x,n,cells,kind)) return false;
  memcpy(r->cells+x,cells,n*sizeof *cells);
  *written=n; return true;
}
/* Give the tail at x its own style, link and protection. A wide print writes
 * both halves alike, so this only follows a pair whose halves were written at
 * different times (a cluster that widened under another pen). */
static bool set_tail(lpage_screen *s,size_t y,size_t x,lpage_cell from) {
  row *r=at(s,y); lpage_cell *c=&r->cells[x];
  lpage_cell tail={0,from.style,from.hyperlink,0,LP_CELL_WIDE_TAIL | (from.flags & LP_CELL_PROTECTED),0};
  if (c->style==tail.style && c->hyperlink==tail.hyperlink && c->flags==tail.flags) return true;
  if (!lpage_retain_cell(s,tail)) return false;
  if (!s->defer_managed && tail.style!=c->style) {
    size_t first; uint32_t *refs=NULL;
    logical_page *g=style_group(s,s->history_count+y,&first);
    bool ok=g && style_prepare(s,g,first,tail.style,&refs);
    if (ok && style_counted(g)) {
      if (refs) { ok=*refs<UINT32_MAX; if (ok) (*refs)++; }
      else ok=style_map_add(&g->style_refs,tail.style);
      if (ok) style_remove(&g->style_refs,c->style,1);
    }
    if (!ok) { lpage_release_cell(s,tail); return false; }
  }
  row_holds(r,x+1,cell_kind(&tail)); lpage_release_cell(s,*c); *c=tail; row_changed(s,r); return true;
}
bool lpage_put(lpage_screen *s,size_t y,size_t x,lpage_cell cell) { return put_cell(s,y,x,cell,true,cell.style); }
bool lpage_put_over(lpage_screen *s,size_t y,size_t x,lpage_cell cell,uint32_t blank) { return put_cell(s,y,x,cell,true,blank); }
bool lpage_put_pair(lpage_screen *s,size_t y,size_t x,lpage_cell head,lpage_cell tail,uint32_t blank) {
  return head.width==2 && put_cell(s,y,x,head,true,blank) && set_tail(s,y,x+1,tail);
}
/* tail is what a width-2 result's second half keeps; NULL takes the base's. */
static bool append(lpage_screen *s,size_t y,size_t x,uint32_t cp,unsigned width,const lpage_cell *tail,uint32_t blank) {
  const lpage_cell *old=lpage_get(s,y,x);
  if (!old || !lpage_codepoint(s,old) || (old->flags & LP_CELL_WIDE_TAIL) || width<1 || width>2
      || (width==2 && x+1==s->columns)) return false;
  size_t length=lpage_grapheme(s,old).length;
  uint32_t old_bytes=grapheme_cell_bytes(s,old),new_bytes=(uint32_t)(length<LG_LIMIT ? length : length-1)*4;
  grapheme_reservation reserved;
  if (!grapheme_reserve(s,y,x,old_bytes,new_bytes,&reserved)) return false;
  lpage_cell cell=*old; uint32_t id;
  if (cell.flags & LP_CELL_GRAPHEME) {
    if (!lgrapheme_append(s->graphemes,cell.codepoint,cp,&id)) { grapheme_finish(&reserved,false); return false; }
  } else {
    uint32_t cps[]={cell.codepoint,cp};
    if (!lgrapheme_acquire(s->graphemes,cps,2,&id)) { grapheme_finish(&reserved,false); return false; }
  }
  if (width==old->width) {
    /* The glyph keeps its cells, its look and its neighbours. */
    row *r=at(s,y); lpage_cell *c=&r->cells[x];
    if (c->flags&LP_CELL_GRAPHEME) lgrapheme_release(s->graphemes,c->codepoint);
    c->codepoint=id; c->flags|=LP_CELL_GRAPHEME; row_holds(r,x+width,cell_kind(c));
    row_changed(s,r); grapheme_finish(&reserved,true); return true;
  }
  cell.codepoint=id; cell.flags|=LP_CELL_GRAPHEME; cell.width=(uint8_t)width;
  /* Rewriting the base rewrites its tail, which may not look like it: hold the
   * tail so an attached mark does not restyle it. */
  lpage_cell held; bool hold=false;
  if (width==2) {
    if (!tail && old->width==2) tail=old+1;
    if (tail) {
      held=*tail; held.codepoint=0; held.flags&=LP_CELL_PROTECTED; hold=true;
      if (!lpage_retain_cell(s,held)) { grapheme_finish(&reserved,false); lgrapheme_release(s->graphemes,id); return false; }
    }
  } else if (old->width==2) {
    /* A narrowed glyph only gives up its second column: that cell stays as a
     * blank with its own pen, link and protection, and a spacer head on the
     * previous row is left alone (Ghostty's print). */
    row *r=at(s,y);
    r->cells[x].width=1; r->cells[x+1].width=1; r->cells[x+1].flags&=(uint8_t)~LP_CELL_WIDE_TAIL;
  }
  s->grapheme_pending=old;
  bool ok=put_cell(s,y,x,cell,width!=old->width,blank); s->grapheme_pending=NULL;
  if (ok && hold) ok=set_tail(s,y,x+1,held);
  if (hold) lpage_release_cell(s,held);
  grapheme_finish(&reserved,ok); lgrapheme_release(s->graphemes,id); return ok;
}
bool lpage_append_grapheme(lpage_screen *s,size_t y,size_t x,uint32_t cp,unsigned width) {
  const lpage_cell *base=lpage_get(s,y,x);
  return append(s,y,x,cp,width,NULL,base ? base->style : 0);
}
bool lpage_widen_grapheme(lpage_screen *s,size_t y,size_t x,uint32_t cp,lpage_cell tail,uint32_t blank) {
  return append(s,y,x,cp,2,&tail,blank);
}
/* Drop what the cells from x to end hold; past the row's extent that is nothing.
 * Neighbours mostly look alike, so styles and links go a run at a time. */
static void release_cells(lpage_screen *s, const row *r, size_t x, size_t end) {
  const lpage_cell *cells = r->cells; if (end > r->used) end = r->used;
  if (r->kind & ROW_CLUSTER) for (size_t i = x; i < end; i++)
    if (cells[i].flags & LP_CELL_GRAPHEME) lgrapheme_release(s->graphemes, cells[i].codepoint);
  if (r->kind & ROW_OWNED) for (size_t i = x; i < end;) {
    uint32_t style = cells[i].style, link = cells[i].hyperlink; size_t from = i;
    do i++; while (i < end && cells[i].style == style && cells[i].hyperlink == link);
    lstyle_release_many(s->styles, style, i - from);
    llink_release_many(s->links, link, i - from);
  }
}
static bool fill(lpage_screen *s, row *r, size_t x, size_t n, uint32_t style, bool release_old) {
  size_t end = x + n;
  if (r->stale && style) settle(r);
  /* Past the row's extent there is nothing to release or to blank. */
  size_t held = end < r->used ? end : r->used;
  if (release_old && s->style_tracking && (style || r->kind & ROW_OWNED)) {
    bool changed = style && end > held;
    for (size_t i=x;i<held && !changed;i++) changed=r->cells[i].style!=style;
    if (changed) styles_dirty_row(s,r);
  }
  if (release_old && s->grapheme_tracking && r->kind & ROW_CLUSTER) {
    for (size_t i=x;i<held;i++) if ((r->cells[i].flags&LP_CELL_GRAPHEME) && &r->cells[i]!=s->grapheme_pending) {
      graphemes_dirty_row(s,r); break;
    }
  }
  if (style && !lstyle_retain_many(s->styles, style, n)) return false;
  if (release_old) release_cells(s, r, x, held);
  if (!style && end >= r->used) truncate_row(r, x);
  else {
    if (style) row_holds(r, end, ROW_OWNED);
    for (size_t i = x; i < end; i++) r->cells[i] = (lpage_cell){ 0, style, 0, 1, 0, 0 };
  }
  row_changed(s,r);
  return true;
}
static bool erase(lpage_screen *s, size_t y, size_t x, size_t n, uint32_t style, bool reach) {
  if (y >= s->rows || x > s->columns || (style && !lstyle_retain(s->styles, style))) return false;
  if (n > s->columns - x) n = s->columns - x;
  row *r = peek(s, y);
  if (n && r->kind & ROW_SPECIAL) {
    size_t end = x + n;
    if (r->stale) settle(r);
    if (r->cells[x].flags & LP_CELL_WIDE_TAIL) x--;
    if (end < s->columns && r->cells[end].flags & LP_CELL_WIDE_TAIL) end++;
    n = end - x;
    if (reach && x==0 && r->cells[0].width==2 && !clear_previous_head(s,y,style,true)) {
      lstyle_release(s->styles,style); return false;
    }
  }
  bool ok = fill(s, r, x, n, style, true);
  if (x == 0 && n == s->columns) r->view.wrapped = false;
  lstyle_release(s->styles, style); return ok;
}
bool lpage_erase(lpage_screen *s, size_t y, size_t x, size_t n, uint32_t style) { return erase(s, y, x, n, style, true); }
bool lpage_clear(lpage_screen *s, size_t y, size_t x, size_t n, uint32_t style) { return erase(s, y, x, n, style, false); }
static bool edit(lpage_screen *s, size_t y, size_t x, size_t n, uint32_t style, bool insert) {
  if (y >= s->rows || x > s->columns || !lstyle_retain(s->styles, style)) return false;
  if (n > s->columns - x) n = s->columns - x;
  row *r = at(s, y);
  if (n) { styles_dirty(s); graphemes_dirty(s); }
  /* Splitting a glyph at either cut boundary erases that whole glyph before
   * ownership is transferred by memmove. Internal whole pairs move intact. */
  size_t boundary = insert ? s->columns - n : x + n;
  /* Only DCH reaches back to the previous row's spacer head (Ghostty's
   * splitCellBoundary); ICH leaves a wide glyph at column 0 joined to it. */
  if (n && ((!insert && x<=1 && r->cells[0].width==2 && !clear_previous_head(s,y,style,true))
       || (x < s->columns && r->cells[x].flags & LP_CELL_WIDE_TAIL && !break_pair(s, r, x, style))
       || (boundary < s->columns && r->cells[boundary].flags & LP_CELL_WIDE_TAIL && !break_pair(s, r, boundary, style)))) {
    lstyle_release(s->styles, style); return false;
  }
  size_t discard = insert ? s->columns - n : x;
  for (size_t i = discard; i < discard + n; i++) lpage_release_cell(s, r->cells[i]);
  size_t tail = s->columns - x - n;
  /* The moved cells leave copies behind, which fill takes for the row's own. */
  if (n) r->used = (uint16_t)s->columns;
  if (insert) memmove(r->cells + x + n, r->cells + x, tail * sizeof(lpage_cell));
  else memmove(r->cells + x, r->cells + x + n, tail * sizeof(lpage_cell));
  bool ok = fill(s, r, insert ? x : s->columns - n, n, style, false);
  if (!insert && tail) r->cells[s->columns - n - 1].flags &= (uint8_t)~LP_CELL_WIDE_HEAD;
  r->cells[s->columns - 1].flags &= (uint8_t)~LP_CELL_WIDE_HEAD;
  /* DCH ends the row's soft wrap; ICH keeps it (Ghostty's deleteChars resets
   * it, insertBlanks does not, and the differential corpus holds us to both). */
  if (!insert) r->view.wrapped = false;
  lstyle_release(s->styles, style); return ok;
}
bool lpage_insert_cells(lpage_screen *s, size_t y, size_t x, size_t n, uint32_t style) { return edit(s, y, x, n, style, true); }
bool lpage_delete_cells(lpage_screen *s, size_t y, size_t x, size_t n, uint32_t style) { return edit(s, y, x, n, style, false); }
static bool reserve_history(lpage_screen *s) {
  if (s->history_count < s->history_capacity) return true;
  size_t capacity = s->history_capacity
    ? (s->history_capacity > s->history_limit / 2 ? s->history_limit : s->history_capacity * 2)
    : 16;
  if (capacity > s->history_limit) capacity = s->history_limit;
  row **history = malloc(capacity * sizeof *history);
  if (!history) return false;
  for (size_t i = 0; i < s->history_count; i++) history[i] = s->history[ring(s->history_head, i, s->history_capacity)];
  free(s->history); s->history = history; s->history_capacity = capacity; s->history_head = 0;
  return true;
}
static bool scroll_one(lpage_screen *s, size_t top, size_t bottom, bool up, bool history, uint32_t style) {
  row *old = peek(s, up ? top : bottom), *blank = old;
  const bool saves = up && history && s->history_limit;
  bool allocated = false; logical_page *page = NULL;
  if (saves) {
    /* The page that will count the new row, when the last one has room. */
    page = s->group_count ? group_at(s, s->group_count - 1) : NULL;
    if (page && page->rows == page->capacity.rows) page = NULL;
    if (!page && !group_reserve(s)) return false;
    if (s->history_count == s->history_limit) blank = s->history[s->history_head];
    else {
      if (!reserve_history(s) || !(blank = new_row(s))) return false;
      allocated = true;
    }
  }
  if (!fill(s, blank, 0, s->columns, style, true)) {
    if (allocated) free_row(s, blank);
    return false;
  }
  blank->view.wrapped = blank->view.continued = false; blank->view.mark = LP_MARK_NONE;
  if (saves) {
    if (page) page->rows++; else if (!group_append(s)) return false;
    if (s->history_count == s->history_limit) {
      group_drop(s,1);
      s->history[s->history_head] = old;
      s->history_head = ring(s->history_head, 1, s->history_capacity);
    } else { s->history[ring(s->history_head, s->history_count, s->history_capacity)] = old; s->history_count++; }
  }
  if (up && top == 0 && bottom + 1 == s->rows) {
    s->head = ring(s->head, 1, s->rows); set(s, bottom, blank);
  } else {
    /* Rows move by reference, one step along the ring. */
    size_t i = ring(s->head, up ? top : bottom, s->rows), last = s->rows - 1;
    for (size_t n = bottom - top; n--;) {
      size_t next = up ? (i == last ? 0 : i + 1) : (i ? i - 1 : last);
      s->visible[i] = s->visible[next]; i = next;
    }
    s->visible[i] = blank;
  }
  /* Appending a default blank to history keeps every retained row in its
   * logical group. fill already invalidated changed evicted style counts. */
  /* A partial region shifts only some rows past history, so the rows below
   * it change logical index and their counts must be rebuilt. */
  if (!(saves && !style && bottom + 1 == s->rows)) { styles_dirty(s); graphemes_dirty(s); }
  return true;
}
bool lpage_scroll(lpage_screen *s, size_t top, size_t bottom, int count, bool history, uint32_t style) {
  if (top > bottom || bottom >= s->rows || (style && !lstyle_retain(s->styles, style))) return false;
  size_t n = (size_t)(count < 0 ? -(int64_t)count : count);
  if (n > bottom - top + 1) n = bottom - top + 1;
  /* A region that starts at the top row feeds history even when its bottom
   * margin is above the screen's: the rows under it stay where they are
   * (Ghostty's index/scrollUp; xterm does the same on the primary screen). */
  history = history && top == 0;
  bool ok = true;
  for (size_t i = 0; i < n && ok; i++) ok = scroll_one(s, top, bottom, count > 0, history, style);
  if (n) s->damage_all = true;
  lstyle_release(s->styles, style); return ok;
}
size_t lpage_history_count(const lpage_screen *s) { return s->history_count; }
const lpage_row *lpage_history(const lpage_screen *s, size_t i) {
  return i < s->history_count ? &old_row(s, i)->view : NULL;
}
void lp_geometry_trim(lpage_screen *s) {
  /* Cold geometry/history cleanup, never a per-line scan while scrolling. */
  s->available = NULL;
  page **link = &s->pages;
  while (*link) {
    page *p = *link;
    if (p->free_bits == UINT16_MAX) { *link = p->next; free(p); s->page_count--; }
    else {
      if (p->free_bits) { p->available = s->available; s->available = p; }
      link = &p->next;
    }
  }
}
void lpage_clear_history(lpage_screen *s) {
  styles_dirty(s);
  graphemes_dirty(s);
  for (size_t i=0;i<s->history_count;i++) free_row(s,old_row(s,i));
  group_drop(s,s->history_count); s->history_count=s->history_head=0; lp_geometry_trim(s);
}
/* These set what a row knows about itself, so they leave a cleared row's blanks
 * unwritten. */
void lpage_wrap(lpage_screen *s, size_t y, bool wrapped) {
  if (y < s->rows) {
    row *r = peek(s, y); r->view.wrapped = wrapped; row_changed(s,r);
    if (!wrapped && r->used == s->columns) r->cells[s->columns - 1].flags &= (uint8_t)~LP_CELL_WIDE_HEAD;
  }
}
void lpage_continue(lpage_screen *s, size_t y, bool continued) { if (y < s->rows) peek(s, y)->view.continued = continued; }
void lpage_split(lpage_screen *s, size_t y, size_t x) {
  row *r = y < s->rows ? peek(s, y) : NULL;
  if (!r || x >= r->used) return;
  lpage_cell *c = &r->cells[x];
  if (c->flags & LP_CELL_WIDE_HEAD) { c->flags &= (uint8_t)~LP_CELL_WIDE_HEAD; row_changed(s, r); return; }
  if (c->flags & LP_CELL_WIDE_TAIL) c--;
  if (c->width != 2) return;
  if (c->flags & LP_CELL_GRAPHEME) { graphemes_dirty_row(s, r); lgrapheme_release(s->graphemes, c->codepoint); }
  for (unsigned half = 0; half < 2; half++) {
    c[half].codepoint = 0; c[half].width = 1; c[half].flags &= LP_CELL_PROTECTED;
  }
  row_changed(s, r);
}
void lpage_mark(lpage_screen *s, size_t y, uint8_t mark) {
  if (y < s->rows && mark <= LP_MARK_OUTPUT) {
    row *r = peek(s, y);
    if (r->view.mark != mark) { r->view.mark = mark; row_changed(s,r); }
  }
}
bool lpage_dirty(const lpage_screen *s, size_t y) { return y < s->rows && (s->damage_all || at(s, y)->dirty); }
void lpage_damage_all(lpage_screen *s) { s->damage_all = true; }
void lpage_touch(lpage_screen *s) {
  for (size_t y = 0; y < s->rows; y++) row_changed(s,at(s, y));
  for (size_t i = 0; i < s->history_count; i++) row_changed(s,old_row(s,i));
  s->damage_all = true;
}
void lpage_ack_damage(lpage_screen *s) {
  s->damage_all = false; for (size_t y = 0; y < s->rows; y++) at(s, y)->dirty = false;
}
lpage_stats lpage_usage(const lpage_screen *s) {
  lpage_stats stats = { s->page_count, s->page_count * PAGE_ROWS, s->history_count, lstyle_count(s->styles), 0,
    llink_count(s->links), llink_bytes(s->links), lgrapheme_count(s->graphemes), lgrapheme_bytes(s->graphemes) };
  stats.bytes = sizeof *s + (s->rows + s->history_capacity) * sizeof(row *)
    + lstyle_bytes(s->styles) + stats.link_bytes + stats.grapheme_bytes + s->group_capacity*sizeof *s->groups;
  for (const page *p=s->pages;p;p=p->next) stats.bytes+=sizeof *p+PAGE_ROWS*p->columns*sizeof(lpage_cell);
  for (size_t i=0;i<s->group_count;i++) {
    const logical_page *g=group_at(s,i);
    size_t sizes[2]={g->style_refs.capacity,g->grapheme_offsets.capacity};
    for (unsigned j=0;j<2;j++) {
      size_t n=sizes[j];
      if (n) stats.bytes+=((n+16+63)&~(size_t)63)+((n*8+63)&~(size_t)63)+((n*4+63)&~(size_t)63);
    }
    stats.bytes+=(size_t)g->grapheme_bitmap.words*sizeof *g->grapheme_bitmap.bits;
  }
  return stats;
}

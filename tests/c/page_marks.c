/* OSC 133 prompt marks kept on the grid's rows (BMUX-27): the mark rides with
 * its row through history push, height transfer and reflow, and a randomized
 * run of writes and resizes keeps every mark on the first row of its line. */
#include "lpage.h"
#include "bterm.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"line %d: %s\n",__LINE__,#x); exit(1); } } while (0)

static const lpage_row *line_at(const lpage_screen *s,size_t i) {
  size_t h=lpage_history_count(s);
  return i<h ? lpage_history(s,i) : lpage_visible(s,i-h);
}
static size_t total_rows(const lpage_screen *s) { return lpage_history_count(s)+lpage_rows(s); }

static void storage(void) {
  lpage_screen *s=lpage_create(4,3,8); CHECK(s);
  CHECK(lpage_visible(s,0)->mark==LP_MARK_NONE);
  uint64_t before=lpage_visible(s,1)->revision;
  lpage_mark(s,1,LP_MARK_PROMPT);
  CHECK(lpage_visible(s,1)->mark==LP_MARK_PROMPT);
  CHECK(lpage_visible(s,1)->revision!=before);           /* a replica resends the row */
  before=lpage_visible(s,1)->revision;
  lpage_mark(s,1,LP_MARK_PROMPT);
  CHECK(lpage_visible(s,1)->revision==before);           /* no change, no new revision */
  lpage_mark(s,9,LP_MARK_PROMPT); lpage_mark(s,0,7);     /* out of range: ignored */
  CHECK(lpage_visible(s,0)->mark==LP_MARK_NONE);
  CHECK(lpage_put(s,1,0,(lpage_cell){'$',0,0,1,0,0}));
  /* erasing the line (a line editor redrawing its prompt) keeps the mark */
  CHECK(lpage_erase(s,1,0,4,0)); CHECK(lpage_visible(s,1)->mark==LP_MARK_PROMPT);
  CHECK(lpage_put(s,1,0,(lpage_cell){'$',0,0,1,0,0}));
  /* pushed into history with its row */
  CHECK(lpage_scroll(s,0,2,2,true,0));
  CHECK(lpage_history_count(s)==2 && lpage_history(s,1)->mark==LP_MARK_PROMPT);
  CHECK(lpage_codepoint(s,&lpage_history(s,1)->cells[0])=='$');
  for (size_t y=0;y<3;y++) CHECK(lpage_visible(s,y)->mark==LP_MARK_NONE);  /* fresh rows start clean */
  /* a region scroll without history reuses the row: it comes back unmarked */
  lpage_mark(s,0,LP_MARK_OUTPUT);
  CHECK(lpage_scroll(s,0,2,1,false,0));
  for (size_t y=0;y<3;y++) CHECK(lpage_visible(s,y)->mark==LP_MARK_NONE);
  /* a full history recycles its oldest row: it comes back unmarked */
  for (int i=0;i<12;i++) { lpage_mark(s,0,LP_MARK_PROMPT); CHECK(lpage_scroll(s,0,2,1,true,0)); }
  CHECK(lpage_history_count(s)==8);
  for (size_t i=0;i<8;i++) CHECK(lpage_history(s,i)->mark==LP_MARK_PROMPT);
  for (size_t y=0;y<3;y++) CHECK(lpage_visible(s,y)->mark==LP_MARK_NONE);
  /* a height change transfers rows, marks included */
  lpage_resize *r=lpage_resize_prepare(s,(lpage_resize_options){4,5,false,true,{0,2,false},{0,0,false},false});
  CHECK(r); lpage_resize_commit(r);
  size_t marked=0; for (size_t i=0;i<total_rows(s);i++) marked+=line_at(s,i)->mark==LP_MARK_PROMPT;
  CHECK(marked==8);
  lpage_clear_history(s);
  marked=0; for (size_t i=0;i<total_rows(s);i++) marked+=line_at(s,i)->mark!=LP_MARK_NONE;
  CHECK(marked<=8);
  lpage_destroy(s);
}

static void feed(bterm *t,const char *text) { CHECK(bterm_feed(t,(const uint8_t *)text,strlen(text))); }

static void terminal_marks(void) {
  bterm *t=bterm_create(10,6,20,NULL,NULL); CHECK(t);
  feed(t,"\033]133;A\a$ ls\033]133;B\a\r\n\033]133;C\aout\r\n\033]133;D;0\a");
  const lpage_screen *s=bterm_screen(t);
  CHECK(lpage_visible(s,0)->mark==LP_MARK_PROMPT);
  CHECK(lpage_visible(s,1)->mark==LP_MARK_OUTPUT);
  CHECK(lpage_visible(s,2)->mark==LP_MARK_NONE);
  /* a continuation prompt (P;k=c) and a secondary one (k=s) are not prompt starts */
  feed(t,"\033]133;P;k=c\a> \r\n\033]133;P;k=s\a. \r\n\033]133;P;k=i\a$ \r\n");
  s=bterm_screen(t);
  CHECK(lpage_visible(s,2)->mark==LP_MARK_NONE && lpage_visible(s,3)->mark==LP_MARK_NONE);
  CHECK(lpage_visible(s,4)->mark==LP_MARK_PROMPT);
  /* C on a row a prompt starts (an empty command) keeps the prompt mark */
  feed(t,"\033]133;N\a$ \033]133;C\a");
  s=bterm_screen(t);
  CHECK(lpage_visible(s,5)->mark==LP_MARK_PROMPT);
  /* a long prompt wraps; narrowing and widening keep the mark on its first row */
  feed(t,"\r\n\033]133;A\aPabcdefghijklmnopqrstuvwxy\r\n");
  CHECK(bterm_resize(t,7,6)); CHECK(bterm_resize(t,23,4)); CHECK(bterm_resize(t,10,6));
  s=bterm_screen(t);
  size_t prompts=0;
  for (size_t i=0;i<total_rows(s);i++) {
    const lpage_row *r=line_at(s,i);
    if (r->mark==LP_MARK_PROMPT) prompts++;
    if (lpage_codepoint(s,&r->cells[0])=='P') CHECK(r->mark==LP_MARK_PROMPT);
    if (i && line_at(s,i-1)->wrapped) CHECK(r->mark==LP_MARK_NONE);
  }
  CHECK(prompts==4);
  bterm_destroy(t);
}

/* Randomized: lines that start with P carry a prompt mark, lines that start
 * with O an output mark; everything after the first cell is lowercase or wide,
 * so only the first row of a line can start with P or O. After any mix of
 * writes and resizes (narrow, wide, short, tall, history bound), a row is
 * marked exactly when it starts a line whose first cell says so. */
static uint32_t seed=0x2a0133b5;
static unsigned rnd(unsigned n) { seed^=seed<<13; seed^=seed>>17; seed^=seed<<5; return seed%n; }
static void check_invariant(const lpage_screen *s,unsigned step) {
  for (size_t i=0;i<total_rows(s);i++) {
    const lpage_row *r=line_at(s,i);
    uint32_t first=lpage_codepoint(s,&r->cells[0]);
    bool start=!i || !line_at(s,i-1)->wrapped;
    uint8_t want=LP_MARK_NONE;
    if (start && first=='P') want=LP_MARK_PROMPT;
    else if (start && first=='O') want=LP_MARK_OUTPUT;
    if (r->mark!=want) {
      fprintf(stderr,"step %u row %zu/%zu: first %u start %d mark %u want %u\n",step,i,total_rows(s),first,start,r->mark,want);
      exit(1);
    }
  }
}
static void randomized(void) {
  for (unsigned round=0;round<40;round++) {
    size_t cols=2+rnd(30),rows=2+rnd(8);
    bterm *t=bterm_create(cols,rows,rnd(3)==0 ? 0 : 5+rnd(60),NULL,NULL); CHECK(t);
    for (unsigned step=0;step<250;step++) {
      unsigned what=rnd(10);
      if (what<7) {
        char line[512]; size_t n=0; bool prompt=rnd(2);
        n+=(size_t)snprintf(line+n,sizeof line-n,"%s%c",prompt ? "\033]133;A\a" : "\033]133;C\a",prompt ? 'P' : 'O');
        unsigned len=rnd(70);
        for (unsigned k=0;k<len && n+8<sizeof line;k++) {
          if (rnd(9)==0) { memcpy(line+n,"\xe4\xb8\x80",3); n+=3; }   /* U+4E00, two columns */
          else line[n++]=(char)('a'+rnd(26));
        }
        memcpy(line+n,"\r\n",3);
        feed(t,line);
      } else {
        size_t c=1+rnd(40),r=1+rnd(12);
        if (c<2) c=2;
        CHECK(bterm_resize(t,c,r));
      }
      check_invariant(bterm_screen(t),step);
    }
    bterm_destroy(t);
  }
}

int main(void) {
  storage(); terminal_marks(); randomized();
  puts("page_marks: row marks through history, height, reflow and 10000 randomized writes/resizes passed");
  return 0;
}

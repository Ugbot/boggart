/* `boggart ctl` terminal verbs (BMUX-38): drive and observe a serve's
 * terminals from a script or an agent with no GUI. They speak the serve's
 * existing /terminals routes over its private Unix socket, so a script gets
 * exactly what an attached client gets: input goes through the same lease
 * checks, keys through the same native encoder (which honours the child's
 * cursor/keypad/kitty modes), and the screen is the same cell grid. */
#include "bctl_internal.h"
#include "bkey.h"
#include <curl/curl.h>
#include "uv.h"
#include <ctype.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <regex.h>
#endif
/* A full 4096-column page is ~32k cells at ~130 JSON bytes each. */
#define SCREEN_LIMIT (8u*1024u*1024u)
#define TEXT_LIMIT 65536u
typedef struct {const char *socket,*terminal;} target;
void bctl_terminal_usage(void) {
  fputs("       boggart ctl [--socket SERVE] terminals [--offset N] [--limit N]\n"
        "       boggart ctl [--socket SERVE] send-text [-t TERM] [--wait-prompt] [--timeout MS] TEXT|-\n"
        "       boggart ctl [--socket SERVE] send-keys [-t TERM] [--wait-prompt] [--timeout MS] KEY...\n"
        "       boggart ctl [--socket SERVE] read-screen [-t TERM] [--json]\n"
        "       boggart ctl [--socket SERVE] screenshot [-t TERM] [--format svg|ansi] [-o FILE]\n"
        "       boggart ctl [--socket SERVE] wait-for [-t TERM] [--timeout MS] [--interval MS] [--regex] PATTERN\n"
        "       boggart ctl [--socket SERVE] wait-for [-t TERM] [--timeout MS] [--interval MS] --prompt [--since N]\n"
        "       boggart ctl completion bash|zsh\n",stderr);
}
static int usage(void){fputs("usage:\n",stderr);bctl_terminal_usage();return 2;}
/* Print the server's own reason: it says which lease, generation or limit refused. */
static void failed(const char *what,int status,const bctl_response *out) {
  cJSON *body=out->data ? cJSON_ParseWithLength(out->data,out->length) : NULL;
  cJSON *error=cJSON_GetObjectItemCaseSensitive(body,"error");
  if(cJSON_IsString(error))fprintf(stderr,"bmux: %s failed (%d): %s\n",what,status,error->valuestring);
  else if(status<0)fprintf(stderr,"bmux: %s failed: serve socket unreachable\n",what);
  else fprintf(stderr,"bmux: %s failed (%d)\n",what,status);
  cJSON_Delete(body);
}
static cJSON *call(const target *t,const char *method,const char *path,cJSON *body,size_t limit,const char *what) {
  bctl_response out={0};out.limit=limit;
  int status=bctl_request(t->socket,method,path,body,limit>TEXT_LIMIT ? 10000L : 5000L,&out);
  cJSON *result=status==200 && out.data ? cJSON_ParseWithLength(out.data,out.length) : NULL;
  if(!result)failed(what,status,&out);
  free(out.data);return result;
}
static int valid_id(const char *id) {
  if(!id || !*id || strlen(id)>128)return 0;
  for(const char *p=id;*p;p++)if(!isalnum((unsigned char)*p) && *p!='-' && *p!='_')return 0;
  return 1;
}
static int number(const char *text,long low,long high,long *out) {
  char *end=NULL;long value=strtol(text,&end,10);
  if(!*text || *end || value<low || value>high)return 0;*out=value;return 1;
}
static double field(cJSON *object,const char *key,double fallback) {
  cJSON *value=cJSON_GetObjectItemCaseSensitive(object,key);return cJSON_IsNumber(value) ? value->valuedouble : fallback;
}
/* Input needs the terminal's current runtime generation, so a script can
 * never type into a restarted process it did not see. */
static long generation(const target *t) {
  char path[256];snprintf(path,sizeof path,"/terminals/%s",t->terminal);
  cJSON *info=call(t,"GET",path,NULL,0,"terminal lookup");if(!info)return -1;
  long g=(long)field(info,"generation",-1);cJSON_Delete(info);return g;
}
/* One cheap row carries the terminal state, including the prompt counter. */
static cJSON *state(const target *t) {
  char path[256];snprintf(path,sizeof path,"/terminals/%s/screen?first=1&count=1",t->terminal);
  return call(t,"GET",path,NULL,SCREEN_LIMIT,"screen read");
}
static long long prompts(const target *t) {
  cJSON *page=state(t);if(!page)return -1;
  long long n=(long long)field(cJSON_GetObjectItemCaseSensitive(page,"state"),"prompts",-1);
  cJSON_Delete(page);return n;
}
typedef struct {char *data;size_t length,capacity;} buffer;
static int append(buffer *b,const char *bytes,size_t n) {
  if(n>SIZE_MAX-b->length-1)return 0;
  if(b->length+n+1>b->capacity) {
    size_t next=b->capacity ? b->capacity : 1024;while(next<b->length+n+1)next*=2;
    char *grown=realloc(b->data,next);if(!grown)return 0;b->data=grown;b->capacity=next;
  }
  memcpy(b->data+b->length,bytes,n);b->length+=n;b->data[b->length]=0;return 1;
}
/* One row as plain text: wide-cell tails skipped, concealed (SGR 8) text
 * blanked as the screen shows it, control bytes never passed to a caller's
 * terminal, trailing blanks dropped. */
static int row_text(cJSON *row,buffer *out) {
  size_t keep=out->length;cJSON *cell;
  cJSON_ArrayForEach(cell,cJSON_GetObjectItemCaseSensitive(row,"cells")) {
    double width=field(cell,"width",1);if(width==0)continue;
    cJSON *text=cJSON_GetObjectItemCaseSensitive(cell,"text");
    int hidden=((long)field(cJSON_GetObjectItemCaseSensitive(cell,"style"),"attrs",0)&32)!=0;
    const char *s=cJSON_IsString(text) && !hidden ? text->valuestring : "";
    if(!*s){for(int i=0;i<(width>1 ? (int)width : 1);i++)if(!append(out," ",1))return 0;continue;}
    for(const unsigned char *p=(const unsigned char *)s;*p;p++) {
      if(*p<32 || *p==127){if(!append(out,"\xEF\xBF\xBD",3))return 0;}
      else if(!append(out,(const char *)p,1))return 0;
    }
    keep=out->length;
  }
  out->length=keep;if(out->data)out->data[keep]=0;
  return 1;
}
/* The visible grid, page by page within the route's 64-row/32k-cell bounds. */
static int screen(const target *t,buffer *text,cJSON **first_page) {
  char path[256];long rows=1,first=1;*first_page=NULL;
  while(first<=rows) {
    long count=64;
    if(*first_page) {
      long cols=(long)field(*first_page,"cols",80);if(cols<1)cols=1;
      if(count*cols>32768)count=32768/cols;if(count<1)count=1;
      if(count>rows-first+1)count=rows-first+1;
      snprintf(path,sizeof path,"/terminals/%s/screen?first=%ld&count=%ld",t->terminal,first,count);
    } else snprintf(path,sizeof path,"/terminals/%s/screen?first=1",t->terminal);
    cJSON *page=call(t,"GET",path,NULL,SCREEN_LIMIT,"screen read");if(!page)return 0;
    if(!*first_page){*first_page=page;rows=(long)field(page,"rows",0);}
    cJSON *row;long got=0;
    cJSON_ArrayForEach(row,cJSON_GetObjectItemCaseSensitive(page,"screen")) {
      if(!row_text(row,text) || !append(text,"\n",1)){if(page!=*first_page)cJSON_Delete(page);return 0;}got++;
    }
    if(page!=*first_page)cJSON_Delete(page);
    if(!got)break;first+=got;
  }
  if(!text->data && !append(text,"",0))return 0;
  return 1;
}
static void trim_blank_tail(buffer *text) {
  while(text->length>=2 && text->data[text->length-1]=='\n' && text->data[text->length-2]=='\n')text->data[--text->length]=0;
  if(text->length==1 && text->data[0]=='\n')text->data[text->length=0]=0;
}
static int read_screen(const target *t,int json) {
  buffer text={0};cJSON *page=NULL;
  if(!screen(t,&text,&page)){free(text.data);cJSON_Delete(page);return 1;}
  trim_blank_tail(&text);
  if(json) {
    cJSON *out=cJSON_CreateObject(),*s=cJSON_GetObjectItemCaseSensitive(page,"state");
    cJSON_AddStringToObject(out,"id",t->terminal);
    cJSON_AddNumberToObject(out,"generation",field(page,"generation",0));
    cJSON_AddNumberToObject(out,"cols",field(page,"cols",0));cJSON_AddNumberToObject(out,"rows",field(page,"rows",0));
    cJSON *cursor=cJSON_AddObjectToObject(out,"cursor");
    cJSON_AddNumberToObject(cursor,"row",field(s,"row",0));cJSON_AddNumberToObject(cursor,"col",field(s,"col",0));
    cJSON_AddBoolToObject(out,"alternate",cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(s,"alternate")));
    cJSON_AddNumberToObject(out,"prompts",field(s,"prompts",0));
    cJSON *lines=cJSON_AddArrayToObject(out,"lines");
    for(char *line=text.data,*end;line && *line;line=end+1) {
      end=strchr(line,'\n');if(!end)break;*end=0;cJSON_AddItemToArray(lines,cJSON_CreateString(line));
    }
    char *encoded=cJSON_PrintUnformatted(out);if(encoded){puts(encoded);free(encoded);}cJSON_Delete(out);
  } else fwrite(text.data,1,text.length,stdout);
  free(text.data);cJSON_Delete(page);return 0;
}
/* ---- screenshot ------------------------------------------------------------
 * The screen as it looks, colours and attributes included, with no GUI and no
 * font on the machine: SVG (a cell grid any browser or image viewer draws) or
 * ANSI (truecolour SGR, what `tmux capture-pane -e` gives). Both come from the
 * same cell grid read-screen reads, so a screenshot never disagrees with it. */
static const unsigned char base16[16][3]={
  {0x1e,0x1e,0x24},{0xcd,0x31,0x31},{0x0d,0xbc,0x79},{0xe5,0xe5,0x10},{0x24,0x72,0xc8},{0xbc,0x3f,0xbc},
  {0x11,0xa8,0xcd},{0xe5,0xe5,0xe5},{0x66,0x66,0x66},{0xf1,0x4c,0x4c},{0x23,0xd1,0x8b},{0xf5,0xf5,0x43},
  {0x3b,0x8e,0xea},{0xd6,0x70,0xd6},{0x29,0xb8,0xdb},{0xff,0xff,0xff}};
#define SHOT_FG 0xe1e1e6u
#define SHOT_BG 0x1e1e24u
#define TAG_INDEXED 0x01000000u
#define TAG_RGB 0x02000000u
/* a style colour (lstyle.h: 0 default, tagged palette index or RGB) as RGB */
static unsigned rgb_of(unsigned long colour,unsigned fallback) {
  if((colour&0xff000000u)==TAG_RGB)return (unsigned)(colour&0xffffffu);
  if((colour&0xff000000u)==TAG_INDEXED) {
    unsigned i=(unsigned)(colour&0xffu);
    if(i<16)return (unsigned)base16[i][0]<<16|(unsigned)base16[i][1]<<8|base16[i][2];
    if(i<232){i-=16;static const unsigned v[6]={0,95,135,175,215,255};return v[i/36]<<16|v[i/6%6]<<8|v[i%6];}
    unsigned g=8+(i-232)*10;return g<<16|g<<8|g;
  }
  return fallback;
}
typedef struct {unsigned long fg,bg,attrs,underline;} cell_style;
static cell_style style_of(cJSON *cell) {
  cJSON *st=cJSON_GetObjectItemCaseSensitive(cell,"style");cell_style out;
  out.fg=(unsigned long)field(st,"fg",0);out.bg=(unsigned long)field(st,"bg",0);
  out.attrs=(unsigned long)field(st,"attrs",0);out.underline=(unsigned long)field(st,"underline",0);
  return out;
}
static int same_style(cell_style a,cell_style b){return a.fg==b.fg && a.bg==b.bg && a.attrs==b.attrs && a.underline==b.underline;}
/* the cell's text, safe for output: control bytes replaced, concealed blanked */
static const char *cell_text(cJSON *cell,cell_style st) {
  cJSON *text=cJSON_GetObjectItemCaseSensitive(cell,"text");
  if((st.attrs&32) || !cJSON_IsString(text) || !*text->valuestring)return " ";
  for(const unsigned char *p=(const unsigned char *)text->valuestring;*p;p++)if(*p<32 || *p==127)return "\xEF\xBF\xBD";
  return text->valuestring;
}
static int append_xml(buffer *b,const char *s) {
  for(;*s;s++) {
    const char *e=*s=='<' ? "&lt;" : *s=='>' ? "&gt;" : *s=='&' ? "&amp;" : *s=='"' ? "&quot;" : NULL;
    if(e ? !append(b,e,strlen(e)) : !append(b,s,1))return 0;
  }
  return 1;
}
static int appendf(buffer *b,const char *fmt,...) {
  char tmp[512];va_list ap;va_start(ap,fmt);int n=vsnprintf(tmp,sizeof tmp,fmt,ap);va_end(ap);
  return n>=0 && (size_t)n<sizeof tmp && append(b,tmp,(size_t)n);
}
#define CELL_W 8.4
#define CELL_H 17.0
/* one row: background rects first, then text runs of one style, each run
 * stretched to its cells (textLength) so the grid holds in any font */
static int svg_row(cJSON *row,long y,buffer *out) {
  buffer text={0};long x=0,run_x=0,run_cells=0;cell_style run={0};int have=0;
  cJSON *cell;
  #define FLUSH() do{ if(have && run_cells>0 && text.length) { \
      unsigned fg=rgb_of(run.fg,SHOT_FG),bg=rgb_of(run.bg,SHOT_BG); if(run.attrs&16){unsigned t2=fg;fg=bg;bg=t2;} \
      int blank=1;for(size_t k=0;k<text.length;k++)if(text.data[k]!=' ')blank=0; \
      if(bg!=SHOT_BG && !appendf(out,"<rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" fill=\"#%06x\"/>\n", \
        run_x*CELL_W,y*CELL_H,run_cells*CELL_W,CELL_H,bg))goto fail; \
      if(!blank) { \
        if(!appendf(out,"<text x=\"%.1f\" y=\"%.1f\" textLength=\"%.1f\" lengthAdjust=\"spacingAndGlyphs\" fill=\"#%06x\"%s%s%s%s>", \
          run_x*CELL_W,y*CELL_H+CELL_H*0.78,run_cells*CELL_W,fg,(run.attrs&1)?" font-weight=\"bold\"":"", \
          (run.attrs&2)?" font-style=\"italic\"":"",(run.attrs&4)?" opacity=\"0.6\"":"", \
          (run.attrs&64)?" text-decoration=\"line-through\"":((run.attrs&0x700)||run.underline)?" text-decoration=\"underline\"":"")) goto fail; \
        if(!append_xml(out,text.data) || !append(out,"</text>\n",8))goto fail; \
      } } text.length=0;if(text.data)text.data[0]=0;run_cells=0; }while(0)
  cJSON_ArrayForEach(cell,cJSON_GetObjectItemCaseSensitive(row,"cells")) {
    double width=field(cell,"width",1);if(width==0)continue;
    cell_style st=style_of(cell);
    if(!have || !same_style(st,run)){FLUSH();run=st;run_x=x;have=1;}
    if(!append(&text,cell_text(cell,st),strlen(cell_text(cell,st))))goto fail;
    run_cells+=width>1 ? (long)width : 1;x+=width>1 ? (long)width : 1;
  }
  FLUSH();
  #undef FLUSH
  free(text.data);return 1;
fail:
  free(text.data);return 0;
}
/* SGR for one style, truecolour, after a reset so runs never bleed */
static int sgr(buffer *out,cell_style st) {
  if(!append(out,"\x1b[0",3))return 0;
  if((st.attrs&1) && !append(out,";1",2))return 0;if((st.attrs&4) && !append(out,";2",2))return 0;
  if((st.attrs&2) && !append(out,";3",2))return 0;if(((st.attrs&0x700)||st.underline) && !append(out,";4",2))return 0;
  if((st.attrs&16) && !append(out,";7",2))return 0;if((st.attrs&32) && !append(out,";8",2))return 0;
  if((st.attrs&64) && !append(out,";9",2))return 0;
  if(st.fg){unsigned c=rgb_of(st.fg,SHOT_FG);if(!appendf(out,";38;2;%u;%u;%u",c>>16,c>>8&255,c&255))return 0;}
  if(st.bg){unsigned c=rgb_of(st.bg,SHOT_BG);if(!appendf(out,";48;2;%u;%u;%u",c>>16,c>>8&255,c&255))return 0;}
  return append(out,"m",1);
}
static int ansi_row(cJSON *row,buffer *out) {
  cJSON *cell;cell_style cur={0};int open=0;size_t keep=out->length;
  cJSON_ArrayForEach(cell,cJSON_GetObjectItemCaseSensitive(row,"cells")) {
    double width=field(cell,"width",1);if(width==0)continue;
    cell_style st=style_of(cell);
    if(!open || !same_style(st,cur)){if(!sgr(out,st))return 0;cur=st;open=1;}
    const char *t=cell_text(cell,st);if(!append(out,t,strlen(t)))return 0;
    if(*t!=' ' || st.bg || (st.attrs&16))keep=out->length;
  }
  out->length=keep;if(out->data)out->data[keep]=0;
  return append(out,"\x1b[0m\n",5);
}
static int screenshot(const target *t,const char *format,const char *file) {
  int svg=!strcmp(format,"svg");if(!svg && strcmp(format,"ansi"))return usage();
  buffer body={0};char path[256];long rows=1,first=1,cols=80;cJSON *head=NULL;int ok=1;
  while(ok && first<=rows) {
    long count=64;
    if(head) {
      if(count*cols>32768)count=32768/cols;if(count<1)count=1;if(count>rows-first+1)count=rows-first+1;
      snprintf(path,sizeof path,"/terminals/%s/screen?first=%ld&count=%ld",t->terminal,first,count);
    } else snprintf(path,sizeof path,"/terminals/%s/screen?first=1",t->terminal);
    cJSON *page=call(t,"GET",path,NULL,SCREEN_LIMIT,"screen read");if(!page){ok=0;break;}
    if(!head){head=page;rows=(long)field(page,"rows",0);cols=(long)field(page,"cols",80);if(cols<1)cols=1;}
    cJSON *row;long got=0;
    cJSON_ArrayForEach(row,cJSON_GetObjectItemCaseSensitive(page,"screen")) {
      if(!(svg ? svg_row(row,first+got-1,&body) : ansi_row(row,&body))){ok=0;break;}got++;
    }
    if(page!=head)cJSON_Delete(page);
    if(!got)break;first+=got;
  }
  buffer out={0};
  if(ok && svg) {
    cJSON *st=cJSON_GetObjectItemCaseSensitive(head,"state");
    long crow=(long)field(st,"row",1),ccol=(long)field(st,"col",1);
    double w=cols*CELL_W,h=rows*CELL_H;
    ok=appendf(&out,"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%.0f\" height=\"%.0f\" viewBox=\"0 0 %.1f %.1f\" "
      "font-family=\"Menlo, Consolas, 'DejaVu Sans Mono', monospace\" font-size=\"14\" xml:space=\"preserve\">\n",w,h,w,h)
      && append(&out,"<title>",7) && append_xml(&out,t->terminal) && append(&out,"</title>\n",9)
      && appendf(&out,"<rect width=\"100%%\" height=\"100%%\" fill=\"#%06x\"/>\n",SHOT_BG)
      && (body.length==0 || append(&out,body.data,body.length))
      && appendf(&out,"<rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" fill=\"#%06x\" opacity=\"0.5\"/>\n</svg>\n",
        (ccol-1)*CELL_W,(crow-1)*CELL_H,CELL_W,CELL_H,SHOT_FG);
  } else if(ok) ok=body.length==0 || append(&out,body.data,body.length);
  if(ok) {
    FILE *f=file ? fopen(file,"wb") : stdout;
    if(!f){fprintf(stderr,"bmux: cannot write %s\n",file);ok=0;}
    else{if(out.length && fwrite(out.data,1,out.length,f)!=out.length)ok=0;if(file && fclose(f))ok=0;}
  }
  free(body.data);free(out.data);cJSON_Delete(head);
  return ok ? 0 : 1;
}
static int wait_prompt(const target *t,long long since,long timeout,long interval) {
  uint64_t deadline=uv_hrtime()+(uint64_t)timeout*1000000u;
  for(;;) {
    long long now=prompts(t);if(now<0)return 1;
    if(now>since)return 0;
    if(uv_hrtime()>=deadline){fprintf(stderr,"bmux: wait-for timed out after %ld ms (prompts %lld)\n",timeout,now);return 1;}
    uv_sleep((unsigned)interval);
  }
}
static int send_input(const target *t,cJSON *input,int wait,long timeout) {
  long long baseline=wait ? prompts(t) : 0;
  long g=baseline<0 ? -1 : generation(t);
  if(g<1){cJSON_Delete(input);return 1;}
  cJSON_AddNumberToObject(input,"generation",(double)g);
  char path[256];snprintf(path,sizeof path,"/terminals/%s/input",t->terminal);
  cJSON *result=call(t,"POST",path,input,0,"input");cJSON_Delete(input);
  if(!result)return 1;cJSON_Delete(result);
  /* The baseline is taken before the input is written, so a command that
   * finishes before the first poll still counts as a new prompt. */
  return wait ? wait_prompt(t,baseline,timeout,100) : 0;
}
static int utf8_one(const char *s) {
  const unsigned char *p=(const unsigned char *)s;size_t n=strlen(s);
  if(n==1)return 1;
  size_t want=p[0]>=0xf0 ? 4 : p[0]>=0xe0 ? 3 : p[0]>=0xc0 ? 2 : 0;
  return want && n==want;
}
/* tmux-style key names, so scripts written for `tmux send-keys` port as-is. */
static const struct {const char *alias,*key;} aliases[]={
  {"enter","enter"},{"return","enter"},{"escape","escape"},{"esc","escape"},{"tab","tab"},
  {"bspace","backspace"},{"backspace","backspace"},{"bs","backspace"},{"up","up"},{"down","down"},
  {"left","left"},{"right","right"},{"home","home"},{"end","end"},{"pageup","page_up"},{"pgup","page_up"},
  {"ppage","page_up"},{"pagedown","page_down"},{"pgdn","page_down"},{"npage","page_down"},
  {"insert","insert"},{"ic","insert"},{"delete","delete"},{"dc","delete"},
};
static cJSON *key_event(const char *spec) {
  unsigned mods=0;const char *name=spec;
  while(strlen(name)>2 && name[1]=='-') {
    if(name[0]=='C')mods|=4;else if(name[0]=='M' || name[0]=='A')mods|=2;else if(name[0]=='S')mods|=1;else break;
    name+=2;
  }
  char lower[64];size_t n=strlen(name);const char *key=NULL,*text=NULL;
  if(n<sizeof lower){for(size_t i=0;i<=n;i++)lower[i]=(char)tolower((unsigned char)name[i]);}else lower[0]=0;
  for(size_t i=0;i<sizeof aliases/sizeof *aliases && lower[0];i++)if(!strcmp(lower,aliases[i].alias)){key=aliases[i].key;break;}
  bkey_code code;
  if(!key && lower[0] && strcmp(lower,"text") && bkey_from_name(lower,strlen(lower),&code))key=lower;
  if(!key && !strcmp(lower,"space"))text=" ";
  if(!key && !text) {
    /* A multi-character word is typed literally, as tmux does; a modifier
     * on it has no single key to apply to. */
    if(!utf8_one(name) && mods){fprintf(stderr,"bmux: unknown key '%s'\n",spec);return NULL;}
    text=name;
  }
  cJSON *event=cJSON_CreateObject(),*value=cJSON_CreateObject();
  cJSON_AddStringToObject(event,"kind","key");cJSON_AddItemToObject(event,"value",value);
  cJSON_AddStringToObject(value,"key",key ? key : "text");
  if(text){
    cJSON_AddStringToObject(value,"text",text);
    if(strlen(text)==1)cJSON_AddNumberToObject(value,"unshifted",(double)(unsigned char)tolower((unsigned char)text[0]));
  }
  if(mods)cJSON_AddNumberToObject(value,"modifiers",mods);
  /* A script's M- means ESC-prefix Alt, never macOS Option composition. */
  cJSON_AddBoolToObject(value,"macos",0);
  return event;
}
static char *read_stdin(void) {
  char *data=malloc(TEXT_LIMIT+1);if(!data)return NULL;
  size_t n=fread(data,1,TEXT_LIMIT+1,stdin);
  if(ferror(stdin) || n>TEXT_LIMIT || memchr(data,0,n)){free(data);fputs("bmux: send-text input must be text up to 64 KiB\n",stderr);return NULL;}
  data[n]=0;return data;
}
static int match(const char *text,const char *pattern,int regex) {
#ifndef _WIN32
  if(regex) {
    regex_t compiled;if(regcomp(&compiled,pattern,REG_EXTENDED|REG_NOSUB|REG_NEWLINE))return -1;
    int hit=!regexec(&compiled,text,0,NULL,0);regfree(&compiled);return hit;
  }
#else
  if(regex)return -1;
#endif
  return strstr(text,pattern)!=NULL;
}
static int completion(int argc,char **argv,int i) {
  if(argc-i!=1)return usage();
  static const char verbs[]="health agents run notify terminals send-text send-keys read-screen screenshot wait-for completion "
    "tree new-workspace select-workspace rename-workspace close-workspace new-surface select-surface rename-surface "
    "close-surface new-split attach focus-pane zoom-pane swap-pane move-view resize-split close-view rename-view balance launch browser "
    "prompt interrupt approve stop remove sessions";
  static const char keys[]="Enter Escape Tab BSpace Space Up Down Left Right Home End PageUp PageDown Insert Delete "
    "F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 F11 F12 C-c C-d C-z C-l";
  if(!strcmp(argv[i],"bash")) {
    printf("# boggart ctl completion for bash: eval \"$(boggart ctl completion bash)\"\n"
      "_boggart_ctl_terminals() { boggart ctl terminals 2>/dev/null | tr ',' '\\n' | sed -n 's/.*\"id\":\"\\([^\"]*\\)\".*/\\1/p'; }\n"
      "_boggart_ctl() {\n"
      "  local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD-1]} i verb= skip=\n"
      "  for ((i=2;i<COMP_CWORD;i++)); do\n"
      "    [[ -n $skip ]] && { skip=; continue; }\n"
      "    [[ ${COMP_WORDS[i]} == --socket ]] && { skip=1; continue; }\n"
      "    verb=${COMP_WORDS[i]}; break\n"
      "  done\n"
      "  [[ ${COMP_WORDS[1]} == ctl ]] || { [[ $COMP_CWORD == 1 ]] && COMPREPLY=($(compgen -W 'ctl' -- \"$cur\")); return; }\n"
      "  [[ $prev == --socket ]] && { COMPREPLY=($(compgen -f -- \"$cur\")); return; }\n"
      "  [[ $prev == -t || $prev == --terminal ]] && { COMPREPLY=($(compgen -W \"$(_boggart_ctl_terminals)\" -- \"$cur\")); return; }\n"
      "  case $verb in\n"
      "    '') COMPREPLY=($(compgen -W '%s' -- \"$cur\"));;\n"
      "    send-keys) COMPREPLY=($(compgen -W '-t --wait-prompt --timeout %s' -- \"$cur\"));;\n"
      "    send-text) COMPREPLY=($(compgen -W '-t --wait-prompt --timeout' -- \"$cur\"));;\n"
      "    read-screen) COMPREPLY=($(compgen -W '-t --json' -- \"$cur\"));;\n"
      "    screenshot) COMPREPLY=($(compgen -W '-t --format -o svg ansi' -- \"$cur\"));;\n"
      "    wait-for) COMPREPLY=($(compgen -W '-t --timeout --interval --regex --prompt --since' -- \"$cur\"));;\n"
      "    terminals|agents) COMPREPLY=($(compgen -W '--offset --limit' -- \"$cur\"));;\n"
      "    prompt|interrupt|stop) COMPREPLY=($(compgen -W '--timeout' -- \"$cur\"));;\n"
      "    remove) COMPREPLY=($(compgen -W '--timeout --stopped' -- \"$cur\"));;\n"
      "    approve) COMPREPLY=($(compgen -W '--timeout --pending --request approve reject' -- \"$cur\"));;\n"
      "    sessions) COMPREPLY=($(compgen -W '--limit' -- \"$cur\"));;\n"
      "    run) COMPREPLY=($(compgen -W '--best-effort --provider --name --' -- \"$cur\"));;\n"
      "    notify) COMPREPLY=($(compgen -W '--provider' -- \"$cur\"));;\n"
      "    browser) COMPREPLY=($(compgen -W '--session --json --remote --clear -i list open navigate back forward reload info snapshot click fill type press eval console network screenshot close' -- \"$cur\"));;\n"
      "    completion) COMPREPLY=($(compgen -W 'bash zsh' -- \"$cur\"));;\n"
      "    tree) COMPREPLY=($(compgen -W '--json' -- \"$cur\"));;\n"
      "    new-split) COMPREPLY=($(compgen -W '-w -s -p --terminal --agent --browser --url left right up down' -- \"$cur\"));;\n"
      "    launch) COMPREPLY=($(compgen -W '-w -s -p --split --no-view --provider --name --cwd --cols --rows --history --' -- \"$cur\"));;\n"
      "    *-workspace|*-surface|attach|*-pane|*-view|balance|resize-split) COMPREPLY=($(compgen -W '-w -s -p --view --index --title --terminal --agent --browser --url' -- \"$cur\"));;\n"
      "  esac\n"
      "}\n"
      "complete -F _boggart_ctl boggart\n",verbs,keys);
    return 0;
  }
  if(!strcmp(argv[i],"zsh")) {
    printf("#compdef boggart\n# boggart ctl completion for zsh: eval \"$(boggart ctl completion zsh)\"\n"
      "_boggart_ctl() {\n"
      "  (( CURRENT == 2 )) && { compadd ctl; return; }\n"
      "  [[ $words[2] == ctl ]] || return\n"
      "  local verb=${words[3]}\n"
      "  [[ $verb == --socket ]] && verb=${words[5]}\n"
      "  case $words[CURRENT-1] in\n"
      "    --socket) _files; return;;\n"
      "    -t|--terminal) compadd -- ${(f)\"$(boggart ctl terminals 2>/dev/null | tr ',' '\\n' | sed -n 's/.*\"id\":\"\\([^\"]*\\)\".*/\\1/p')\"}; return;;\n"
      "  esac\n"
      "  if (( CURRENT == 3 )) || { [[ $words[3] == --socket ]] && (( CURRENT == 5 )); }; then compadd -- %s; return; fi\n"
      "  case $verb in\n"
      "    send-keys) compadd -- -t --wait-prompt --timeout %s;;\n"
      "    send-text) compadd -- -t --wait-prompt --timeout;;\n"
      "    read-screen) compadd -- -t --json;;\n"
      "    screenshot) compadd -- -t --format -o svg ansi;;\n"
      "    wait-for) compadd -- -t --timeout --interval --regex --prompt --since;;\n"
      "    terminals|agents) compadd -- --offset --limit;;\n"
      "    prompt|interrupt|stop) compadd -- --timeout;;\n"
      "    remove) compadd -- --timeout --stopped;;\n"
      "    approve) compadd -- --timeout --pending --request approve reject;;\n"
      "    sessions) compadd -- --limit;;\n"
      "    run) compadd -- --best-effort --provider --name --;;\n"
      "    notify) compadd -- --provider;;\n"
      "    browser) compadd -- --session --json --remote --clear -i list open navigate back forward reload info snapshot click fill type press eval console network screenshot close;;\n"
      "    completion) compadd -- bash zsh;;\n"
      "    tree) compadd -- --json;;\n"
      "    new-split) compadd -- -w -s -p --terminal --agent --browser --url left right up down;;\n"
      "    launch) compadd -- -w -s -p --split --no-view --provider --name --cwd --cols --rows --history --;;\n"
      "    *-workspace|*-surface|attach|*-pane|*-view|balance|resize-split) compadd -- -w -s -p --view --index --title --terminal --agent --browser --url;;\n"
      "  esac\n"
      "}\n"
      "compdef _boggart_ctl boggart\n",verbs,keys);
    return 0;
  }
  return usage();
}
int bctl_terminal_verb(const char *socket,const char *verb,int argc,char **argv,int i) {
  static const char *const verbs[]={"terminals","send-text","send-keys","read-screen","screenshot","wait-for","completion",NULL};
  int known=0;for(int k=0;verbs[k];k++)if(!strcmp(verb,verbs[k]))known=1;
  if(!known)return -1;
  if(!strcmp(verb,"completion"))return completion(argc,argv,i);
  target t={socket,getenv("BOGGART_TERMINAL_ID")};
  long timeout=10000,interval=100,offset=0,limit=64;long long since=-1;
  int json=0,wait=0,regex=0,prompt=0;const char *positional[64];int count=0;
  const char *format="svg",*file=NULL;
  while(i<argc) {
    const char *a=argv[i++];
    int takes=!strcmp(a,"-t") || !strcmp(a,"--terminal") || !strcmp(a,"--timeout") || !strcmp(a,"--interval")
      || !strcmp(a,"--since") || !strcmp(a,"--offset") || !strcmp(a,"--limit")
      || !strcmp(a,"--format") || !strcmp(a,"-o");
    if(count==0 && takes) {
      if(i>=argc)return usage();const char *v=argv[i++];long n;
      if(!strcmp(a,"-t") || !strcmp(a,"--terminal"))t.terminal=v;
      else if(!strcmp(a,"--format"))format=v;
      else if(!strcmp(a,"-o"))file=v;
      else if(!strcmp(a,"--timeout")){if(!number(v,0,86400000,&timeout))return usage();}
      else if(!strcmp(a,"--interval")){if(!number(v,10,60000,&interval))return usage();}
      else if(!strcmp(a,"--since")){if(!number(v,0,2147483647,&n))return usage();since=n;}
      else if(!strcmp(a,"--offset")){if(!number(v,0,4096,&offset))return usage();}
      else if(!number(v,1,64,&limit))return usage();
    }
    else if(count==0 && !strcmp(a,"--json"))json=1;
    else if(count==0 && !strcmp(a,"--wait-prompt"))wait=1;
    else if(count==0 && !strcmp(a,"--regex"))regex=1;
    else if(count==0 && !strcmp(a,"--prompt"))prompt=1;
    else if(count==0 && !strcmp(a,"--")){while(i<argc && count<64)positional[count++]=argv[i++];if(i<argc)return usage();}
    else if(count<64)positional[count++]=a;
    else return usage();
  }
  if(!socket || !bctl_private_socket(socket)) {
    fputs("bmux: private serve socket unavailable (set BOGGART_SERVE_SOCKET or pass --socket)\n",stderr);return 1;
  }
  if(!strcmp(verb,"terminals")) {
    if(count)return usage();
    char path[128];snprintf(path,sizeof path,"/terminals?offset=%ld&limit=%ld",offset,limit);
    cJSON *list=call(&t,"GET",path,NULL,0,"terminal list");if(!list)return 1;
    char *encoded=cJSON_PrintUnformatted(list);if(encoded){puts(encoded);free(encoded);}
    cJSON_Delete(list);return 0;
  }
  if(!valid_id(t.terminal)){fputs("bmux: no terminal: pass -t ID (see `boggart ctl terminals`)\n",stderr);return 2;}
  if(!strcmp(verb,"read-screen")){if(count)return usage();return read_screen(&t,json);}
  if(!strcmp(verb,"screenshot")){if(count)return usage();return screenshot(&t,format,file);}
  if(!strcmp(verb,"send-text")) {
    if(count!=1)return usage();
    char *owned=NULL;const char *text=positional[0];
    if(!strcmp(text,"-")){owned=read_stdin();if(!owned)return 1;text=owned;}
    if(strlen(text)>TEXT_LIMIT){free(owned);return usage();}
    cJSON *input=cJSON_CreateObject();cJSON_AddStringToObject(input,"text",text);free(owned);
    return send_input(&t,input,wait,timeout);
  }
  if(!strcmp(verb,"send-keys")) {
    if(!count)return usage();
    cJSON *input=cJSON_CreateObject(),*events=cJSON_AddArrayToObject(input,"events");
    for(int k=0;k<count;k++) {
      cJSON *event=key_event(positional[k]);if(!event){cJSON_Delete(input);return 2;}
      cJSON_AddItemToArray(events,event);
    }
    return send_input(&t,input,wait,timeout);
  }
  /* wait-for */
  if(prompt) {
    if(count || regex)return usage();
    if(since<0){since=prompts(&t);if(since<0)return 1;}
    return wait_prompt(&t,since,timeout,interval);
  }
  if(count!=1 || !*positional[0] || since>=0)return usage();
  if(match("",positional[0],regex)<0){fputs("bmux: invalid --regex pattern\n",stderr);return 2;}
  uint64_t deadline=uv_hrtime()+(uint64_t)timeout*1000000u;
  for(;;) {
    buffer text={0};cJSON *page=NULL;int ok=screen(&t,&text,&page);cJSON_Delete(page);
    int hit=ok ? match(text.data,positional[0],regex) : 0;free(text.data);
    if(!ok)return 1;
    if(hit>0)return 0;
    if(uv_hrtime()>=deadline){fprintf(stderr,"bmux: wait-for timed out after %ld ms\n",timeout);return 1;}
    uv_sleep((unsigned)interval);
  }
}

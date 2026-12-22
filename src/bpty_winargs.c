#include "bpty_winargs.h"
#include "uv.h"
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define MAX_ARGS 4096
#define MAX_OVERRIDES 64
/* CreateProcessW rejects command lines over 32767 UTF-16 units; failing here
 * gives the caller a clear error instead of a truncated child argv. */
#define MAX_COMMAND_LINE 32767

static bool plain(const char *arg) {
  if (!*arg) return false;
  for (const char *p=arg;*p;p++) if (*p==' ' || *p=='\t' || *p=='\n' || *p=='\v' || *p=='"') return false;
  return true;
}

int bpty_win_command_line(char *const *argv,char **out) {
  if (!argv || !argv[0] || !out) return UV_EINVAL;
  *out=NULL;
  if (strchr(argv[0],'"')) return UV_EINVAL;
  size_t bound=1,count=0;
  for (;argv[count];count++) {
    if (count>=MAX_ARGS) return UV_E2BIG;
    size_t n=strlen(argv[count]);
    if (n>MAX_COMMAND_LINE) return UV_E2BIG;
    bound+=2*n+3; /* every byte may double (backslash run before a quote) plus quotes and a space */
  }
  char *line=malloc(bound); if (!line) return UV_ENOMEM;
  size_t used=0;
  for (size_t i=0;i<count;i++) {
    const char *arg=argv[i];
    if (i) line[used++]=' ';
    if (plain(arg)) { size_t n=strlen(arg); memcpy(line+used,arg,n); used+=n; continue; }
    line[used++]='"';
    if (!i) { size_t n=strlen(arg); memcpy(line+used,arg,n); used+=n; line[used++]='"'; continue; }
    for (const char *p=arg;;) {
      size_t slashes=0; while (*p=='\\') { slashes++; p++; }
      /* Backslashes are literal unless they precede a quote, including the
       * closing quote we add: only then must each be doubled. */
      if (!*p) { memset(line+used,'\\',slashes*2); used+=slashes*2; break; }
      if (*p=='"') { memset(line+used,'\\',slashes*2+1); used+=slashes*2+1; line[used++]='"'; p++; continue; }
      memset(line+used,'\\',slashes); used+=slashes; line[used++]=*p++;
    }
    line[used++]='"';
  }
  line[used]=0;
  if (used>MAX_COMMAND_LINE) { free(line); return UV_E2BIG; }
  *out=line; return 0;
}

/* Entries like "=C:=C:\dir" are per-drive working directories; their name
 * includes the leading '=', so the separator is the next '='. */
static size_t name_length(const char *entry) {
  const char *equal=strchr(entry+(entry[0]=='=' ? 1 : 0),'=');
  return equal ? (size_t)(equal-entry) : strlen(entry);
}
static int upper(int c) { return c>='a' && c<='z' ? c-'a'+'A' : c; }
static int compare_names(const char *a,size_t an,const char *b,size_t bn) {
  for (size_t i=0;i<an && i<bn;i++) {
    int ca=upper((unsigned char)a[i]),cb=upper((unsigned char)b[i]);
    if (ca!=cb) return ca<cb ? -1 : 1;
  }
  return an<bn ? -1 : an>bn;
}
static bool reserved(const char *entry) {
  size_t n=name_length(entry);
  static const char *const names[]={"TERM","COLORTERM"};
  for (size_t i=0;i<sizeof names/sizeof *names;i++)
    if (!compare_names(entry,n,names[i],strlen(names[i]))) return true;
  static const char prefix[]="BOGGART_AGENT_CHANNEL_";
  return n>=sizeof prefix-1 && !compare_names(entry,sizeof prefix-1,prefix,sizeof prefix-1);
}
static int compare_entries(const void *a,const void *b) {
  const char *x=*(const char *const *)a,*y=*(const char *const *)b;
  return compare_names(x,name_length(x),y,name_length(y));
}

int bpty_win_environment_block(char *const *base,char *const *overrides,char **out,size_t *length) {
  if (!out || !length) return UV_EINVAL;
  *out=NULL; *length=0;
  size_t base_count=0,extra=0;
  if (base) while (base[base_count]) base_count++;
  if (overrides) while (overrides[extra]) { if (++extra>MAX_OVERRIDES) return UV_E2BIG; }
  for (size_t i=0;i<extra;i++) if (!strchr(overrides[i],'=') || overrides[i][0]=='=') return UV_EINVAL;
  if (base_count>(SIZE_MAX/sizeof(char *))-extra-3) return UV_ENOMEM;
  const char **entries=malloc((base_count+extra+3)*sizeof *entries); if (!entries) return UV_ENOMEM;
  size_t used=0;
  for (size_t i=0;i<base_count;i++) {
    const char *entry=base[i]; if (!*entry || reserved(entry)) continue;
    size_t n=name_length(entry); bool replaced=false;
    for (size_t j=0;j<extra && !replaced;j++) replaced=!compare_names(entry,n,overrides[j],name_length(overrides[j]));
    if (!replaced) entries[used++]=entry;
  }
  for (size_t i=0;i<extra;i++) if (!reserved(overrides[i])) entries[used++]=overrides[i];
  entries[used++]="TERM=xterm-256color"; entries[used++]="COLORTERM=truecolor";
  qsort(entries,used,sizeof *entries,compare_entries);
  size_t bytes=1;
  for (size_t i=0;i<used;i++) bytes+=strlen(entries[i])+1;
  char *block=malloc(bytes); if (!block) { free(entries); return UV_ENOMEM; }
  size_t at=0;
  for (size_t i=0;i<used;i++) { size_t n=strlen(entries[i])+1; memcpy(block+at,entries[i],n); at+=n; }
  block[at++]=0;
  free(entries); *out=block; *length=at; return 0;
}

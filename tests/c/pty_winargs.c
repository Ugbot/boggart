/* The Windows ConPTY backend's quoting and environment rules, run on every
 * platform because there is no Windows runner to catch a broken argv. */
#include "bpty_winargs.h"
#include "uv.h"
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define CHECK(c) do { if (!(c)) { fprintf(stderr,"line %d: %s\n",__LINE__,#c); exit(1); } } while (0)

/* Independent splitter following the documented MSVC runtime rules
 * ("Parsing C command-line arguments"): argv[0] ends at the first unquoted
 * space and quotes only toggle; later arguments use the 2n / 2n+1 backslash
 * rules, and "" inside a quoted run is a literal quote. */
static size_t split(const char *line,char out[][256],size_t max) {
  size_t count=0; const char *p=line;
  char *o=out[count]; bool quoted=false;
  while (*p && (quoted || (*p!=' ' && *p!='\t'))) { if (*p=='"') quoted=!quoted; else *o++=*p; p++; }
  *o=0; count++;
  for (;;) {
    while (*p==' ' || *p=='\t') p++;
    if (!*p || count==max) break;
    o=out[count]; quoted=false;
    while (*p) {
      size_t slashes=0; while (*p=='\\') { slashes++; p++; }
      if (*p=='"') {
        for (size_t i=0;i<slashes/2;i++) *o++='\\';
        if (slashes%2) { *o++='"'; p++; continue; }
        if (quoted && p[1]=='"') { *o++='"'; p+=2; continue; }
        quoted=!quoted; p++; continue;
      }
      for (size_t i=0;i<slashes;i++) *o++='\\';
      if (!*p || (!quoted && (*p==' ' || *p=='\t'))) break;
      *o++=*p++;
    }
    *o=0; count++;
  }
  return count;
}
static void roundtrip(char *const *argv) {
  char *line=NULL; CHECK(!bpty_win_command_line(argv,&line));
  static char parsed[16][256]; size_t n=split(line,parsed,16);
  size_t count=0; while (argv[count]) count++;
  if (n!=count) { fprintf(stderr,"split %zu want %zu: [%s]\n",n,count,line); exit(1); }
  for (size_t i=0;i<count;i++) if (strcmp(parsed[i],argv[i])) { fprintf(stderr,"arg %zu [%s] want [%s] line [%s]\n",i,parsed[i],argv[i],line); exit(1); }
  free(line);
}
static void expect_line(char *const *argv,const char *want) {
  char *line=NULL; CHECK(!bpty_win_command_line(argv,&line));
  if (strcmp(line,want)) { fprintf(stderr,"got [%s] want [%s]\n",line,want); exit(1); }
  free(line);
}
static void command_lines(void) {
  expect_line((char *[]){"cmd.exe",NULL},"cmd.exe");
  expect_line((char *[]){"C:\\Program Files\\x.exe","/c","echo hi",NULL},"\"C:\\Program Files\\x.exe\" /c \"echo hi\"");
  expect_line((char *[]){"a","",NULL},"a \"\"");
  expect_line((char *[]){"a","say \"hi\"",NULL},"a \"say \\\"hi\\\"\"");
  /* A trailing backslash run must double before the closing quote, or the
   * quote is escaped and swallows the next argument. */
  expect_line((char *[]){"a","C:\\dir with space\\",NULL},"a \"C:\\dir with space\\\\\"");
  expect_line((char *[]){"a","C:\\plain\\",NULL},"a C:\\plain\\");
  roundtrip((char *[]){"prog","",NULL});
  roundtrip((char *[]){"C:\\tools\\prog.exe","a b","\\\\server\\share\\","\\\"","tab\there","x\\\\\"y",NULL});
  roundtrip((char *[]){"prog","\"\"","\\","\\\\ ","end\\",NULL});
  char *line=NULL;
  CHECK(bpty_win_command_line((char *[]){"bad\"name",NULL},&line)==UV_EINVAL && !line);
  CHECK(bpty_win_command_line((char *[]){NULL},&line)==UV_EINVAL);
  size_t big=40000; char *huge=malloc(big+1); CHECK(huge); memset(huge,'x',big); huge[big]=0;
  CHECK(bpty_win_command_line((char *[]){"a",huge,NULL},&line)==UV_E2BIG && !line);
  free(huge);
}
static size_t entries(const char *block,size_t length,const char *out[64]) {
  size_t n=0; const char *p=block;
  while (*p) { CHECK(n<64); out[n++]=p; p+=strlen(p)+1; }
  CHECK((size_t)(p-block)+1==length);
  return n;
}
static void environments(void) {
  char *base[]={"Path=C:\\Windows","term=dumb","HOME=C:\\Users\\a","=C:=C:\\work","BOGGART_AGENT_CHANNEL_FD=9",
    "boggart_agent_channel_handle=7","Colorterm=no","zeta=1",NULL};
  char *overrides[]={"PATH=C:\\bin","Extra=value with spaces","TERM=vt100",NULL};
  char *block=NULL; size_t length=0;
  CHECK(!bpty_win_environment_block(base,overrides,&block,&length));
  const char *got[64]; size_t n=entries(block,length,got);
  /* Sorted by name ignoring case; '=' sorts before letters. Overrides win
   * case-insensitively; the terminal owns TERM, COLORTERM and the channel. */
  const char *want[]={"=C:=C:\\work","COLORTERM=truecolor","Extra=value with spaces","HOME=C:\\Users\\a",
    "PATH=C:\\bin","TERM=xterm-256color","zeta=1"};
  CHECK(n==sizeof want/sizeof *want);
  for (size_t i=0;i<n;i++) if (strcmp(got[i],want[i])) { fprintf(stderr,"env %zu [%s] want [%s]\n",i,got[i],want[i]); exit(1); }
  free(block);
  CHECK(!bpty_win_environment_block(NULL,NULL,&block,&length));
  n=entries(block,length,got); CHECK(n==2); free(block);
  CHECK(bpty_win_environment_block(base,(char *[]){"novalue",NULL},&block,&length)==UV_EINVAL && !block);
  char *many[66]; for (int i=0;i<65;i++) many[i]="A=1"; many[65]=NULL;
  CHECK(bpty_win_environment_block(base,many,&block,&length)==UV_E2BIG);
}
int main(void) {
  command_lines(); environments();
  puts("pty_winargs ok"); return 0;
}

/* The ConPTY transport (src/bpty_win.c) against real child processes: spawn,
 * output, input, resize, exit code and kill. The Windows counterpart of
 * pty_transport.c; the binary is its own child.
 *
 * It runs only on Windows. Elsewhere pty_windows_link builds and links it, so
 * a missing symbol shows without a Windows host, but proves nothing about
 * behaviour.
 *
 * Every wait is on the event under test. The deadlines only bound a hang. */
#include "bpty.h"
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#define HANG_MS 120000
#define CHECK(c) do { if (!(c)) { fprintf(stderr,"line %d: %s (error %lu)\n",__LINE__,#c,(unsigned long)GetLastError()); exit(1); } } while (0)

/* --- child side: stderr is the pseudo console, so a failed CHECK shows up on
 * the parent's screen dump, and exit code 1 is never an expected status. --- */
static void output(const char *text) {
  HANDLE out=GetStdHandle(STD_OUTPUT_HANDLE); DWORD left=(DWORD)strlen(text),n;
  while (left) { CHECK(WriteFile(out,text,left,&n,NULL) && n); text+=n; left-=n; }
}
static BOOL WINAPI ignore_close(DWORD event) { (void)event; Sleep(INFINITE); return TRUE; }
static int child(int argc,char **argv) {
  HANDLE in=GetStdHandle(STD_INPUT_HANDLE),out=GetStdHandle(STD_OUTPUT_HANDLE); DWORD mode;
  const char *test=argv[2];
  if (!GetConsoleMode(in,&mode) || !GetConsoleMode(out,&mode)) return 90; /* attached to something else */
  CHECK(SetConsoleMode(in,0)); /* raw: no line buffering, no echo */
  if (!strcmp(test,"exit")) { output("FINAL"); return 7; }
  if (!strcmp(test,"still-active")) return STILL_ACTIVE;
  if (!strcmp(test,"context")) {
    const char *value=getenv("BMUX_PTY_VALUE"); CHECK(value && !strcmp(value,"value with spaces"));
    CHECK(argc==6 && !strcmp(argv[0],"bmux-custom-argv0"));
    CHECK(!strcmp(argv[3],"two words") && !strcmp(argv[4],"quo\"te\\") && !*argv[5]);
    wchar_t cwd[MAX_PATH],expected[MAX_PATH];
    CHECK(GetCurrentDirectoryW(MAX_PATH,cwd) && GetWindowsDirectoryW(expected,MAX_PATH) && !_wcsicmp(cwd,expected));
    output("CONTEXT_OK"); return 7;
  }
  if (!strcmp(test,"hang")) CHECK(SetConsoleCtrlHandler(ignore_close,TRUE));
  output("READY\r\n");
  if (!strcmp(test,"hang")) Sleep(INFINITE);
  if (!strcmp(test,"echo")) {
    const char *expected="first second third"; char got[32]; DWORD length=0,n;
    while (length<strlen(expected)) { CHECK(ReadFile(in,got+length,(DWORD)strlen(expected)-length,&n,NULL) && n); length+=n; }
    CHECK(!memcmp(got,expected,length)); output("INPUT_OK"); return 7;
  }
  if (!strcmp(test,"resize")) {
    /* ResizePseudoConsole only posts the size to the console host, so the
     * child waits for the host to apply it. The parent bounds the wait. */
    for (;;) {
      CONSOLE_SCREEN_BUFFER_INFO info; CHECK(GetConsoleScreenBufferInfo(out,&info));
      int columns=info.srWindow.Right-info.srWindow.Left+1,rows=info.srWindow.Bottom-info.srWindow.Top+1;
      if (columns==123 && rows==45) break;
      Sleep(10);
    }
    output("RESIZE_OK"); return 7;
  }
  return 91;
}

/* --- parent side --- */
typedef struct { uv_loop_t loop; uv_timer_t deadline; bterm *core; bpty *pty; } fixture;
static fixture *current;
static char self[MAX_PATH*4];
static bool contains(bterm *core,const char *needle) {
  const lpage_screen *screen=bterm_screen(core);
  for (size_t y=0;y<lpage_rows(screen);y++) {
    const lpage_row *row=lpage_visible(screen,y); size_t match=0;
    for (size_t x=0;x<lpage_columns(screen);x++) {
      if (lpage_codepoint(screen,&row->cells[x])==(unsigned char)needle[match]) { if (!needle[++match]) return true; }
      else match=0;
    }
  }
  return false;
}
static void explain(void) {
  bpty_status s=bpty_state(current->pty);
  fprintf(stderr,"state: exited=%d eof=%d status=%d error=%d read=%llu; screen:\n",s.exited,s.eof,s.exit_status,s.error,(unsigned long long)s.bytes_read);
  const lpage_screen *screen=bterm_screen(current->core);
  for (size_t y=0;y<lpage_rows(screen);y++) {
    const lpage_row *row=lpage_visible(screen,y);
    for (size_t x=0;x<lpage_columns(screen);x++) { uint32_t c=lpage_codepoint(screen,&row->cells[x]); fputc(c>=32 && c<127 ? (int)c : ' ',stderr); }
    fputc('\n',stderr);
  }
}
#define EXPECT(c) do { if (!(c)) { fprintf(stderr,"line %d: %s\n",__LINE__,#c); explain(); exit(1); } } while (0)
static void timeout(uv_timer_t *timer) { (void)timer; fprintf(stderr,"ConPTY test hung\n"); if (current->pty) explain(); exit(1); }
/* Newer console hosts query the terminal at start and wait for its answer. */
static bool reply(void *context,const uint8_t *bytes,size_t length) {
  fixture *f=context; if (f->pty) (void)bpty_write(f->pty,bytes,length); return true;
}
static void begin(fixture *f) {
  memset(f,0,sizeof *f); current=f; CHECK(!uv_loop_init(&f->loop));
  CHECK(!uv_timer_init(&f->loop,&f->deadline)); CHECK(!uv_timer_start(&f->deadline,timeout,HANG_MS,0)); uv_unref((uv_handle_t *)&f->deadline);
  f->core=bterm_create(80,24,100,reply,f); CHECK(f->core);
}
static void end(fixture *f) {
  bpty_destroy(f->pty); f->pty=NULL; bterm_destroy(f->core); f->core=NULL;
  uv_run(&f->loop,UV_RUN_DEFAULT); /* the deadline still bounds the retirement */
  uv_close((uv_handle_t *)&f->deadline,NULL);
  uv_run(&f->loop,UV_RUN_DEFAULT); CHECK(!uv_loop_close(&f->loop));
}
static void spawn(fixture *f,const char *mode) {
  char *args[]={self,"--child",(char *)mode,NULL}; int error;
  f->pty=bpty_open(&f->loop,f->core,(bpty_options){.command=self,.argv=args},&error);
  if (!f->pty) { fprintf(stderr,"open %s: %s\n",mode,uv_strerror(error)); exit(1); }
  CHECK(!error && bpty_state(f->pty).pid>0);
}
static void await_text(fixture *f,const char *text) {
  while (!contains(f->core,text)) { EXPECT(!bpty_state(f->pty).eof); uv_run(&f->loop,UV_RUN_ONCE); }
}
static void completed(fixture *f,int status) {
  uv_run(&f->loop,UV_RUN_DEFAULT); bpty_status s=bpty_state(f->pty);
  EXPECT(s.exited && s.eof && s.exit_status==status && !s.term_signal && !s.error && !s.queued_bytes);
}
static void output_and_exit(void) {
  /* The child is gone before the loop first reads: its last output must still
   * arrive, and before EOF. */
  fixture f; begin(&f); spawn(&f,"exit"); completed(&f,7); EXPECT(contains(f.core,"FINAL"));
  int64_t group; CHECK(bpty_foreground_group(f.pty,&group)==UV_EPIPE);
  CHECK(bpty_write(f.pty,(const uint8_t *)"x",1)==UV_EPIPE); end(&f);
  /* 259 is what GetExitCodeProcess reports for a live process. */
  begin(&f); spawn(&f,"still-active"); completed(&f,STILL_ACTIVE); end(&f);
}
static void context(void) {
  wchar_t wide[MAX_PATH]; char cwd[MAX_PATH*4]; CHECK(GetWindowsDirectoryW(wide,MAX_PATH));
  CHECK(WideCharToMultiByte(CP_UTF8,0,wide,-1,cwd,sizeof cwd,NULL,NULL));
  char *args[]={"bmux-custom-argv0","--child","context","two words","quo\"te\\","",NULL};
  char *env[]={"BMUX_PTY_VALUE=value with spaces",NULL}; int error;
  fixture f; begin(&f);
  f.pty=bpty_open(&f.loop,f.core,(bpty_options){.command=self,.cwd=cwd,.argv=args,.env=env},&error); CHECK(f.pty && !error);
  completed(&f,7); EXPECT(contains(f.core,"CONTEXT_OK")); end(&f);
}
static void input(void) {
  fixture f; begin(&f); spawn(&f,"echo"); await_text(&f,"READY");
  /* The loop does not run between these, so the later ones queue behind the
   * write in flight. */
  CHECK(!bpty_write(f.pty,(const uint8_t *)"first ",6)); CHECK(!bpty_write(f.pty,(const uint8_t *)"second ",7));
  CHECK(!bpty_write(f.pty,(const uint8_t *)"third",5)); CHECK(bpty_state(f.pty).queued_bytes>=12);
  CHECK(bpty_write(f.pty,(const uint8_t *)"x",32u*1024u*1024u+1)==UV_ENOBUFS);
  completed(&f,7); EXPECT(contains(f.core,"INPUT_OK")); end(&f);
}
static void resize(void) {
  fixture f; begin(&f); spawn(&f,"resize"); await_text(&f,"READY");
  CHECK(bpty_resize(f.pty,0,45)==UV_EINVAL && bpty_resize(f.pty,123,4097)==UV_EINVAL);
  CHECK(!bpty_resize(f.pty,123,45));
  CHECK(lpage_columns(bterm_screen(f.core))==123 && lpage_rows(bterm_screen(f.core))==45);
  completed(&f,7); EXPECT(contains(f.core,"RESIZE_OK"));
  CHECK(bpty_resize(f.pty,80,24)==UV_EPIPE); end(&f);
}
static HANDLE watch(fixture *f) {
  int64_t group; CHECK(bpty_foreground_group(f->pty,&group)==UV_ENOTSUP);
  /* Held open so the pid cannot be reused under the check. */
  HANDLE process=OpenProcess(SYNCHRONIZE,FALSE,(DWORD)bpty_state(f->pty).pid); CHECK(process);
  CHECK(WaitForSingleObject(process,0)==WAIT_TIMEOUT); return process;
}
static void kill_child(void) {
  /* The child blocks in its close handler, so only termination ends it. */
  fixture f; begin(&f); spawn(&f,"hang"); await_text(&f,"READY"); HANDLE process=watch(&f);
  end(&f); CHECK(WaitForSingleObject(process,0)==WAIT_OBJECT_0); CloseHandle(process);
  begin(&f); spawn(&f,"hang"); await_text(&f,"READY"); process=watch(&f);
  bpty_shutdown(&f.loop); bpty_status s=bpty_state(f.pty); CHECK(s.exited && s.eof && !s.error);
  CHECK(WaitForSingleObject(process,0)==WAIT_OBJECT_0); CloseHandle(process); end(&f);
}
static void redirected_parent(void) {
  /* A server's own handles are files or pipes. The child must get the pseudo
   * console, not copies of them. */
  HANDLE nul=CreateFileW(L"NUL",GENERIC_READ|GENERIC_WRITE,FILE_SHARE_READ|FILE_SHARE_WRITE,NULL,OPEN_EXISTING,0,NULL);
  CHECK(nul!=INVALID_HANDLE_VALUE);
  const DWORD names[]={STD_INPUT_HANDLE,STD_OUTPUT_HANDLE,STD_ERROR_HANDLE}; HANDLE saved[3];
  for (int i=0;i<3;i++) { saved[i]=GetStdHandle(names[i]); CHECK(SetStdHandle(names[i],nul)); }
  fixture f; begin(&f); spawn(&f,"exit");
  for (int i=0;i<3;i++) CHECK(SetStdHandle(names[i],saved[i]));
  CloseHandle(nul); completed(&f,7); EXPECT(contains(f.core,"FINAL")); end(&f);
}
static void errors(void) {
  char *args[]={self,"--child","exit",NULL}; int error;
  bpty_options cases[]={{.command="C:\\no\\such\\bmux-command.exe",.argv=args},{.command="no-such-bmux-command",.argv=args},
    {.command=self,.cwd="C:\\no\\such\\bmux-directory",.argv=args},{.command=self,.argv=args,.control_fd=3}};
  for (size_t i=0;i<sizeof cases/sizeof *cases;i++) {
    fixture f; begin(&f); f.pty=bpty_open(&f.loop,f.core,cases[i],&error);
    int expected=i==3 ? UV_ENOTSUP : UV_ENOENT;
    if (f.pty || error!=expected) { fprintf(stderr,"error case %u: %d, expected %d\n",(unsigned)i,error,expected); exit(1); }
    end(&f);
  }
}
int main(int argc,char **argv) {
  if (argc>=3 && !strcmp(argv[1],"--child")) return child(argc,argv);
  if (!GetProcAddress(GetModuleHandleW(L"kernel32.dll"),"CreatePseudoConsole")) { puts("no ConPTY before Windows 10 1809"); return 77; }
  wchar_t path[MAX_PATH]; DWORD n=GetModuleFileNameW(NULL,path,MAX_PATH); CHECK(n && n<MAX_PATH);
  CHECK(WideCharToMultiByte(CP_UTF8,0,path,-1,self,sizeof self,NULL,NULL));
  errors(); output_and_exit(); context(); input(); resize(); kill_child(); redirected_parent();
  puts("ConPTY spawn, output, queued input, resize, exit code, kill and redirected parent pass"); return 0;
}

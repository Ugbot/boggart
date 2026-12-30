/* Windows ConPTY transport behind the bpty interface (BMUX-22).
 *
 * Built only on Windows; the POSIX transport lives in bpty.c. Nothing here has
 * run on Windows yet, so its runtime behaviour is unqualified. The runtime
 * test is tests/c/pty_windows.c (ctest pty_windows, Windows only). Elsewhere,
 * where zig is installed, pty_windows_compile and pty_windows_link cross-compile
 * this file and link it with that test and libuv. Its string rules are tested
 * on every platform through bpty_winargs.c.
 *
 * Mapping from the POSIX transport:
 *   forkpty/openpty     -> CreatePseudoConsole over two libuv pipe pairs
 *   SIGCHLD + waitpid   -> RegisterWaitForSingleObject waking a uv_async
 *   SIGHUP, then KILL   -> ClosePseudoConsole (CTRL_CLOSE_EVENT), then
 *                          TerminateProcess after the same 250 ms grace
 *   TIOCSWINSZ          -> ResizePseudoConsole
 *   tcgetpgrp           -> no Windows equivalent: UV_ENOTSUP
 *   control_fd          -> not ported (lchannel uses socketpair): UV_ENOTSUP */
#ifdef _WIN32
#include "bpty.h"
#include "bpty_winargs.h"
#include <windows.h>
#include <io.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

/* ConPTY entry points are resolved at run time: linking them directly would
 * stop the whole executable loading on Windows before 10 1809, where the
 * rest of boggart still works. Those systems get UV_ENOSYS from open. */
typedef void *bpty_hpcon;
typedef HRESULT (WINAPI *create_console_fn)(COORD,HANDLE,HANDLE,DWORD,bpty_hpcon *);
typedef HRESULT (WINAPI *resize_console_fn)(bpty_hpcon,COORD);
typedef void (WINAPI *close_console_fn)(bpty_hpcon);
#ifndef PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE
#define PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE 0x00020016
#endif
static struct { create_console_fn create; resize_console_fn resize; close_console_fn close; } conpty;
static bool conpty_load(void) {
  if (conpty.create) return true;
  HMODULE kernel=GetModuleHandleW(L"kernel32.dll"); if (!kernel) return false;
  /* Each pointer is the same value whichever thread stores it. */
  conpty.resize=(resize_console_fn)(void (*)(void))GetProcAddress(kernel,"ResizePseudoConsole");
  conpty.close=(close_console_fn)(void (*)(void))GetProcAddress(kernel,"ClosePseudoConsole");
  create_console_fn create=(create_console_fn)(void (*)(void))GetProcAddress(kernel,"CreatePseudoConsole");
  if (!create || !conpty.resize || !conpty.close) return false;
  conpty.create=create; return true;
}

void bpty_reexec(int argc,char **argv) { (void)argc; (void)argv; }
void bpty_raise_files(void) {}

#define IO_BUDGET (256u * 1024u)
#define QUEUE_LIMIT (32u * 1024u * 1024u)
struct bpty {
  uv_loop_t *loop;
  struct bpty *registry_next;
  uv_pipe_t output, input; /* output: we read the console; input: we write keys */
  uv_async_t exited;
  uv_timer_t kill_timer;
  uv_write_t write_request;
  uv_work_t close_work;
  bterm *core;
  HANDLE process, wait;
  bpty_hpcon console;
  int handles;
  bool output_init, input_init, exited_init, timer_init, released, writing, console_closing;
  bpty_status state;
  uint8_t *queue, *in_flight;
  size_t queue_capacity, queue_head, queue_length, in_flight_length;
  char read_buffer[16384];
  void (*notify)(void *); void *notify_context;
};
static _Thread_local bpty *registry;
static _Thread_local uv_loop_t *shutdown_loop;
static void changed(bpty *t) { t->state.revision++; if (t->notify) t->notify(t->notify_context); }
void bpty_set_notify(bpty *t,void (*notify)(void *),void *context) {
  if (t) { t->notify=notify; t->notify_context=context; }
}
static int system_error(DWORD code) { return code ? uv_translate_sys_error((int)code) : UV_EIO; }
static int hresult_error(HRESULT hr) {
  return HRESULT_FACILITY(hr)==FACILITY_WIN32 ? system_error(HRESULT_CODE(hr)) : (hr==E_OUTOFMEMORY ? UV_ENOMEM : UV_EIO);
}
static void freed(bpty *t) {
  if (t->released && !t->handles && !t->process && !t->console && !t->console_closing) {
    bpty **entry=&registry; while (*entry && *entry!=t) entry=&(*entry)->registry_next;
    if (*entry) *entry=t->registry_next;
    free(t->queue); free(t->in_flight); free(t);
  }
}
static void closed(uv_handle_t *h) {
  bpty *t=h->data;
  if (h==(uv_handle_t *)&t->output) t->output_init=false;
  else if (h==(uv_handle_t *)&t->input) t->input_init=false;
  else if (h==(uv_handle_t *)&t->exited) t->exited_init=false;
  else if (h==(uv_handle_t *)&t->kill_timer) t->timer_init=false;
  t->handles--; freed(t);
}
static void close_handle(uv_handle_t *h) { if (!uv_is_closing(h)) uv_close(h,closed); }
static void stop_io(bpty *t) {
  if (t->output_init) close_handle((uv_handle_t *)&t->output);
  if (t->input_init) close_handle((uv_handle_t *)&t->input);
  t->queue_head=t->queue_length=0;
}
/* ClosePseudoConsole blocks until the console host has written its last
 * output, and on Windows 10 that output has to be read by someone. Calling
 * it on the loop thread, which is the reader, would deadlock, so it runs on
 * the threadpool and the loop keeps draining. */
static void close_console_work(uv_work_t *w) { bpty *t=w->data; conpty.close(t->console); }
static void close_console_done(uv_work_t *w,int status) {
  (void)status; bpty *t=w->data; t->console=NULL; t->console_closing=false; freed(t);
}
static void close_console(bpty *t) {
  if (!t->console || t->console_closing) return;
  t->console_closing=true; t->close_work.data=t;
  if (uv_queue_work(t->loop,&t->close_work,close_console_work,close_console_done)) {
    /* No threadpool: our pipe ends are closed first so the host's writes
     * fail instead of blocking this synchronous close. */
    stop_io(t); conpty.close(t->console); t->console=NULL; t->console_closing=false;
  }
}
static void reap(bpty *t) {
  if (!t->process) return;
  if (WaitForSingleObject(t->process,0)!=WAIT_OBJECT_0) return;
  DWORD code=0;
  if (!GetExitCodeProcess(t->process,&code)) { if (!t->state.error) t->state.error=system_error(GetLastError()); code=(DWORD)-1; }
  /* INVALID_HANDLE_VALUE waits out a callback already running, so no
   * uv_async_send can race the close below. */
  if (t->wait) { UnregisterWaitEx(t->wait,INVALID_HANDLE_VALUE); t->wait=NULL; }
  CloseHandle(t->process); t->process=NULL;
  t->state.exited=true; t->state.exit_status=(int)code; changed(t);
  if (t->exited_init) close_handle((uv_handle_t *)&t->exited);
  if (t->timer_init) { uv_timer_stop(&t->kill_timer); close_handle((uv_handle_t *)&t->kill_timer); }
  /* The host holds the output pipe open after its last client exits; closing
   * it is what delivers EOF to the reader. */
  close_console(t);
}
static void exited_async(uv_async_t *h) { reap(h->data); }
static void CALLBACK exited_wait(void *context,BOOLEAN timed_out) {
  (void)timed_out; bpty *t=context; uv_async_send(&t->exited);
}
static void kill_deadline(uv_timer_t *h) {
  bpty *t=h->data;
  reap(t); /* Never terminate a handle after reaping it. */
  if (t->process) {
    TerminateProcess(t->process,1);
    /* Without a registered wait (open failed after CreateProcess) nothing
     * else would ever reap it, and the object could never be freed. */
    if (!t->wait) { WaitForSingleObject(t->process,5000); reap(t); }
  }
  uv_timer_stop(h);
}
static void terminate_child(bpty *t) {
  if (!t->process) return;
  close_console(t); /* CTRL_CLOSE_EVENT to every client: the SIGHUP analogue */
  if (!t->timer_init || uv_timer_start(&t->kill_timer,kill_deadline,250,0)) TerminateProcess(t->process,1);
}
static void failed(bpty *t,int error) {
  if (!t->state.error) t->state.error=error;
  t->state.eof=true; changed(t); stop_io(t); terminate_child(t);
}
static void flush(bpty *t);
static void written(uv_write_t *request,int status) {
  bpty *t=request->data; t->writing=false; t->in_flight_length=0;
  if (status==UV_ECANCELED) return; /* handle closing; state already final */
  changed(t);
  if (status<0) { failed(t,status); return; }
  flush(t);
}
/* One write in flight from a private copy, so the queue can grow or compact
 * while the kernel still owns the previous chunk. */
static void flush(bpty *t) {
  if (t->writing || !t->queue_length || !t->input_init || uv_is_closing((uv_handle_t *)&t->input)) return;
  if (!t->in_flight && !(t->in_flight=malloc(IO_BUDGET))) { failed(t,UV_ENOMEM); return; }
  size_t count=t->queue_length<IO_BUDGET ? t->queue_length : IO_BUDGET;
  memcpy(t->in_flight,t->queue+t->queue_head,count);
  t->queue_head+=count; t->queue_length-=count; if (!t->queue_length) t->queue_head=0;
  uv_buf_t buffer=uv_buf_init((char *)t->in_flight,(unsigned)count);
  t->write_request.data=t; t->in_flight_length=count;
  int error=uv_write(&t->write_request,(uv_stream_t *)&t->input,&buffer,1,written);
  if (error) { t->in_flight_length=0; failed(t,error); return; }
  t->writing=true;
}
static void allocate(uv_handle_t *h,size_t suggested,uv_buf_t *buffer) {
  (void)suggested; bpty *t=h->data; *buffer=uv_buf_init(t->read_buffer,sizeof t->read_buffer);
}
static void readable(uv_stream_t *stream,ssize_t n,const uv_buf_t *buffer) {
  bpty *t=stream->data;
  if (n>0) {
    t->state.read_callbacks++; t->state.bytes_read+=(uint64_t)n; changed(t);
    if (t->core && !bterm_feed(t->core,(const uint8_t *)buffer->base,(size_t)n)) failed(t,UV_ENOMEM);
    return;
  }
  if (!n) return;
  if (n==UV_EOF) {
    t->state.eof=true; changed(t);
    if (t->core && !bterm_finish(t->core) && !t->state.error) t->state.error=UV_ENOMEM;
    stop_io(t); return;
  }
  failed(t,(int)n);
}
int bpty_write(bpty *t,const uint8_t *bytes,size_t length) {
  if (!t || !t->input_init || t->released || t->state.error || t->state.eof) return UV_EPIPE;
  if (length && !bytes) return UV_EINVAL;
  if (length>QUEUE_LIMIT-t->queue_length-t->in_flight_length) return UV_ENOBUFS;
  if (!length) return 0;
  size_t needed=t->queue_length+length;
  if (needed>t->queue_capacity) {
    size_t capacity=t->queue_capacity ? t->queue_capacity : 4096;
    while (capacity<needed) capacity*=2;
    uint8_t *next=malloc(capacity); if (!next) return UV_ENOMEM;
    if (t->queue_length) memcpy(next,t->queue+t->queue_head,t->queue_length);
    free(t->queue); t->queue=next; t->queue_capacity=capacity; t->queue_head=0;
  } else if (length>t->queue_capacity-t->queue_head-t->queue_length) {
    memmove(t->queue,t->queue+t->queue_head,t->queue_length); t->queue_head=0;
  }
  memcpy(t->queue+t->queue_head+t->queue_length,bytes,length); t->queue_length+=length;
  changed(t);
  /* As on POSIX: once accepted, failure is asynchronous state, never a
   * partial return that would make the caller resend written bytes. */
  flush(t); return 0;
}
typedef struct { bpty *term; unsigned columns,rows; int error; } resize_request;
static bool resize_console(void *context) {
  resize_request *r=context; COORD size={(SHORT)r->columns,(SHORT)r->rows};
  HRESULT hr=conpty.resize(r->term->console,size);
  if (FAILED(hr)) { r->error=hresult_error(hr); return false; }
  return true;
}
int bpty_resize(bpty *t,unsigned columns,unsigned rows) {
  if (!columns || !rows || columns>4096 || rows>4096) return UV_EINVAL;
  if (!t || !t->console || t->console_closing || t->released || !t->core) return UV_EPIPE;
  resize_request request={t,columns,rows,0};
  if (!bterm_resize_guarded(t->core,columns,rows,resize_console,&request)) return request.error ? request.error : UV_ENOMEM;
  changed(t); return 0;
}
int bpty_foreground_group(const bpty *t,int64_t *group) {
  if (!group) return UV_EINVAL;
  if (!t || t->released || t->state.exited) return UV_EPIPE;
  return UV_ENOTSUP;
}
bpty_status bpty_state(const bpty *t) {
  if (!t) return (bpty_status){.error=UV_EINVAL,.exited=true,.eof=true,.exit_status=-1};
  bpty_status state=t->state; state.queued_bytes=t->queue_length+t->in_flight_length; return state;
}
void bpty_destroy(bpty *t) {
  if (!t || t->released) return;
  t->released=true; t->core=NULL; t->notify=NULL; t->notify_context=NULL;
  stop_io(t); reap(t);
  if (t->process) terminate_child(t);
  else {
    if (t->exited_init) close_handle((uv_handle_t *)&t->exited);
    if (t->timer_init) close_handle((uv_handle_t *)&t->kill_timer);
    close_console(t);
  }
  freed(t);
}
void bpty_shutdown(uv_loop_t *loop) {
  shutdown_loop=loop;
  for (bpty *t=registry;t;t=t->registry_next) if (t->loop==loop) {
    t->notify=NULL; t->notify_context=NULL;
    t->core=NULL; t->state.eof=true; t->state.revision++; stop_io(t);
    reap(t);
    if (t->process) {
      TerminateProcess(t->process,1);
      /* Termination is asynchronous; a bounded wait keeps teardown from
       * hanging on a process the kernel cannot finish killing. */
      WaitForSingleObject(t->process,5000); reap(t);
    }
    if (t->process) {
      /* Still alive past the bound: abandon it rather than leave a wait
       * that would signal an async handle about to be closed. */
      if (t->wait) { UnregisterWaitEx(t->wait,INVALID_HANDLE_VALUE); t->wait=NULL; }
      CloseHandle(t->process); t->process=NULL; t->state.exited=true;
      if (!t->state.error) t->state.error=UV_ETIMEDOUT;
    }
    if (t->exited_init) close_handle((uv_handle_t *)&t->exited);
    if (t->timer_init) { uv_timer_stop(&t->kill_timer); close_handle((uv_handle_t *)&t->kill_timer); }
    close_console(t);
  }
  for (;;) {
    bool pending=false;
    for (bpty *t=registry;t;t=t->registry_next) if (t->loop==loop && (t->handles || t->console_closing)) { pending=true; break; }
    if (!pending) break;
    uv_run(loop,UV_RUN_NOWAIT);
  }
  shutdown_loop=NULL;
}

static wchar_t *widen(const char *text,int length) {
  int n=MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,text,length,NULL,0);
  if (n<=0) return NULL;
  wchar_t *wide=malloc(((size_t)n+1)*sizeof *wide); if (!wide) return NULL;
  if (MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,text,length,wide,n)!=n) { free(wide); return NULL; }
  wide[n]=0; return wide;
}
static char *narrow(const wchar_t *text) {
  int n=WideCharToMultiByte(CP_UTF8,0,text,-1,NULL,0,NULL,NULL);
  if (n<=0) return NULL;
  char *bytes=malloc((size_t)n); if (!bytes) return NULL;
  if (WideCharToMultiByte(CP_UTF8,0,text,-1,bytes,n,NULL,NULL)!=n) { free(bytes); return NULL; }
  return bytes;
}
static wchar_t *full_path(const wchar_t *path) {
  DWORD n=GetFullPathNameW(path,0,NULL,NULL); if (!n) return NULL;
  wchar_t *full=malloc((size_t)n*sizeof *full); if (!full) return NULL;
  DWORD got=GetFullPathNameW(path,n,full,NULL);
  if (!got || got>=n) { free(full); return NULL; }
  return full;
}
/* CreateProcessW given only a command line searches the parent's directory,
 * not options.cwd, and runs argv[0] rather than options.command. Resolving
 * the image ourselves keeps the POSIX contract: command is what runs, a
 * relative path is relative to cwd, and a bare name searches PATH. */
static int resolve_command(const char *command,const wchar_t *cwd,wchar_t **out) {
  *out=NULL;
  wchar_t *wide=widen(command,-1); if (!wide) return UV_EINVAL;
  bool has_path=wcschr(wide,L'\\') || wcschr(wide,L'/') || wcschr(wide,L':');
  if (has_path) {
    bool absolute=wide[0]==L'\\' || wide[0]==L'/' || (wide[0] && wide[1]==L':');
    wchar_t *joined=wide;
    if (!absolute && cwd) {
      size_t a=wcslen(cwd),b=wcslen(wide);
      joined=malloc((a+b+2)*sizeof *joined); if (!joined) { free(wide); return UV_ENOMEM; }
      memcpy(joined,cwd,a*sizeof *joined); joined[a]=L'\\'; memcpy(joined+a+1,wide,(b+1)*sizeof *joined);
    }
    *out=full_path(joined); if (joined!=wide) free(joined); free(wide);
    if (!*out) return UV_ENOMEM;
    if (GetFileAttributesW(*out)==INVALID_FILE_ATTRIBUTES) { free(*out); *out=NULL; return UV_ENOENT; }
    return 0;
  }
  DWORD n=SearchPathW(NULL,wide,L".exe",0,NULL,NULL);
  if (!n) { DWORD code=GetLastError(); free(wide); return code==ERROR_FILE_NOT_FOUND ? UV_ENOENT : system_error(code); }
  wchar_t *found=malloc((size_t)n*sizeof *found); if (!found) { free(wide); return UV_ENOMEM; }
  DWORD got=SearchPathW(NULL,wide,L".exe",n,found,NULL); free(wide);
  if (!got || got>=n) { free(found); return UV_ENOENT; }
  *out=found; return 0;
}
/* Parent environment as UTF-8 entries for the portable block builder. */
static int parent_environment(char ***out) {
  *out=NULL;
  wchar_t *strings=GetEnvironmentStringsW(); if (!strings) return system_error(GetLastError());
  size_t count=0; for (const wchar_t *p=strings;*p;p+=wcslen(p)+1) count++;
  char **entries=calloc(count+1,sizeof *entries);
  int error=entries ? 0 : UV_ENOMEM; size_t i=0;
  for (const wchar_t *p=strings;!error && *p;p+=wcslen(p)+1)
    if (!(entries[i++]=narrow(p))) error=UV_ENOMEM;
  FreeEnvironmentStringsW(strings);
  if (error && entries) { for (size_t j=0;j<count;j++) free(entries[j]); free(entries); return error; }
  *out=entries; return 0;
}
bpty *bpty_open(uv_loop_t *loop,bterm *core,bpty_options options,int *error_out) {
  int error=UV_EINVAL; bpty *t=NULL;
  uv_file output_fds[2]={-1,-1},input_fds[2]={-1,-1};
  char *line=NULL,*block=NULL,**parent=NULL; size_t block_length=0;
  wchar_t *wide_line=NULL,*wide_block=NULL,*wide_cwd=NULL,*application=NULL;
  LPPROC_THREAD_ATTRIBUTE_LIST attributes=NULL; bool attributes_init=false;
  if (loop && loop==shutdown_loop) { error=UV_ECANCELED; goto done; }
  if (!loop || !core || !options.command || !*options.command || !options.argv || !options.argv[0]) goto done;
  if (options.control_fd>2) { error=UV_ENOTSUP; goto done; }
  if (!conpty_load()) { error=UV_ENOSYS; goto done; }
  if (options.cwd) {
    wchar_t *raw=widen(options.cwd,-1); if (!raw) goto done;
    wide_cwd=full_path(raw); free(raw); if (!wide_cwd) { error=UV_ENOMEM; goto done; }
  }
  if ((error=resolve_command(options.command,wide_cwd,&application))) goto done;
  if ((error=bpty_win_command_line(options.argv,&line))) goto done;
  if (!(wide_line=widen(line,-1))) { error=UV_EINVAL; goto done; }
  if ((error=parent_environment(&parent))) goto done;
  if ((error=bpty_win_environment_block(parent,options.env,&block,&block_length))) goto done;
  if (block_length>INT_MAX || !(wide_block=widen(block,(int)block_length))) { error=UV_EINVAL; goto done; }

  t=calloc(1,sizeof *t); if (!t) { error=UV_ENOMEM; goto done; }
  t->loop=loop; t->registry_next=registry; registry=t;
  t->core=core; t->state.exit_status=-1;
  if ((error=uv_async_init(loop,&t->exited,exited_async))) goto done;
  t->exited_init=true; t->handles++; t->exited.data=t;
  if ((error=uv_timer_init(loop,&t->kill_timer))) goto done;
  t->timer_init=true; t->handles++; t->kill_timer.data=t;
  /* Our ends are overlapped so libuv reads/writes them on its completion
   * port; the console host's ends stay synchronous, as ConPTY expects. */
  if ((error=uv_pipe(output_fds,UV_NONBLOCK_PIPE,0))) goto done;
  if ((error=uv_pipe(input_fds,0,UV_NONBLOCK_PIPE))) goto done;
  const lpage_screen *screen=bterm_screen(core);
  COORD size={(SHORT)lpage_columns(screen),(SHORT)lpage_rows(screen)};
  HRESULT hr=conpty.create(size,(HANDLE)_get_osfhandle(input_fds[0]),(HANDLE)_get_osfhandle(output_fds[1]),0,&t->console);
  if (FAILED(hr)) { t->console=NULL; error=hresult_error(hr); goto done; }

  SIZE_T attribute_bytes=0;
  InitializeProcThreadAttributeList(NULL,1,0,&attribute_bytes);
  if (!(attributes=malloc(attribute_bytes))) { error=UV_ENOMEM; goto done; }
  if (!InitializeProcThreadAttributeList(attributes,1,0,&attribute_bytes)) { error=system_error(GetLastError()); goto done; }
  attributes_init=true;
  if (!UpdateProcThreadAttribute(attributes,0,PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,t->console,sizeof t->console,NULL,NULL)) {
    error=system_error(GetLastError()); goto done;
  }
  STARTUPINFOEXW startup; memset(&startup,0,sizeof startup);
  startup.StartupInfo.cb=sizeof startup; startup.lpAttributeList=attributes;
  /* Without this flag CreateProcess hands the child copies of our own standard
   * handles even with bInheritHandles=FALSE. In a server whose stdout is a file
   * or pipe the child would then bypass the pseudo console. Null handles make
   * it open the console it is attached to. */
  startup.StartupInfo.dwFlags=STARTF_USESTDHANDLES;
  PROCESS_INFORMATION info; memset(&info,0,sizeof info);
  /* bInheritHandles=FALSE: the child must reach the console only through
   * the attribute, never through a stray inherited copy of our pipe ends. */
  if (!CreateProcessW(application,wide_line,NULL,NULL,FALSE,EXTENDED_STARTUPINFO_PRESENT|CREATE_UNICODE_ENVIRONMENT,
      wide_block,wide_cwd,&startup.StartupInfo,&info)) { error=system_error(GetLastError()); goto done; }
  CloseHandle(info.hThread);
  t->process=info.hProcess; t->state.pid=(int64_t)info.dwProcessId;
  if (!RegisterWaitForSingleObject(&t->wait,t->process,exited_wait,t,INFINITE,WT_EXECUTEONLYONCE)) {
    t->wait=NULL; error=system_error(GetLastError()); goto done;
  }
  /* The console host duplicated its ends; ours stay open only to libuv. */
  _close(input_fds[0]); input_fds[0]=-1; _close(output_fds[1]); output_fds[1]=-1;
  if ((error=uv_pipe_init(loop,&t->output,0))) goto done;
  t->output_init=true; t->handles++; t->output.data=t;
  if ((error=uv_pipe_open(&t->output,output_fds[0]))) goto done;
  output_fds[0]=-1;
  if ((error=uv_pipe_init(loop,&t->input,0))) goto done;
  t->input_init=true; t->handles++; t->input.data=t;
  if ((error=uv_pipe_open(&t->input,input_fds[1]))) goto done;
  input_fds[1]=-1;
  if ((error=uv_read_start((uv_stream_t *)&t->output,allocate,readable))) goto done;
  reap(t); /* One startup race check, as on POSIX. */
done:
  for (int i=0;i<2;i++) { if (output_fds[i]>=0) _close(output_fds[i]); if (input_fds[i]>=0) _close(input_fds[i]); }
  if (attributes_init) DeleteProcThreadAttributeList(attributes);
  free(attributes); free(line); free(block); free(wide_line); free(wide_block); free(wide_cwd); free(application);
  if (parent) { for (size_t i=0;parent[i];i++) free(parent[i]); free(parent); }
  if (error && t) { bpty_destroy(t); t=NULL; }
  if (error_out) *error_out=error;
  return t;
}
#endif

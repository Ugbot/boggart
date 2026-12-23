/* One raw input byte paints one marker cell with (byte,64,192). No shell or echo.
 *
 * With no arguments the marker is cell 1,1 of an otherwise empty screen.
 *
 * Flood mode (BMUX-28): each argument is a shell command. Input byte '1'..'9'
 * starts that command and relays its output to the terminal, '0' stops it and
 * goes back to the idle marker. A flood overwrites every cell it can reach, so
 * while one runs the marker is cell 1 of the last row and the flood scrolls
 * above it. The scroll region starts at row 1, so scrolled lines still enter
 * history as they would for a bare command. A command that ends is started
 * again: a flood lasts as long as the measurement needs. */
#define _DEFAULT_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

typedef struct {
  const char *command; /* NULL when idle */
  pid_t pid;
  int out, last_row;
  unsigned long long relayed; /* by the current process, to refuse a silent one */
} Flood;

static int put(const char *bytes, size_t n) {
  size_t at=0;
  while (at<n) {
    ssize_t written=write(STDOUT_FILENO,bytes+at,n-at);
    if (written<0 && errno==EINTR) continue;
    if (written<=0) return 1;
    at+=(size_t)written;
  }
  return 0;
}
static int paint(const Flood *flood, unsigned char byte) {
  char output[96];
  /* DECSC/DECRC put the flood's cursor back exactly where it was. */
  int n=flood->command
    ? snprintf(output,sizeof output,"\0337\033[%d;1H\033[48;2;%u;64;192m \033[0m\0338",flood->last_row,byte)
    : snprintf(output,sizeof output,"\033[?25l\033[H\033[48;2;%u;64;192m \033[0m",byte);
  return put(output,(size_t)n);
}
static int spawn(Flood *flood, const char *command) {
  int fds[2];
  if (pipe(fds)) return 1;
  pid_t pid=fork();
  if (pid<0) { close(fds[0]); close(fds[1]); return 1; }
  if (!pid) {
    dup2(fds[1],STDOUT_FILENO); close(fds[0]); close(fds[1]);
    close(STDIN_FILENO);
    execl("/bin/sh","sh","-c",command,(char *)NULL);
    _exit(127);
  }
  close(fds[1]);
  flood->command=command; flood->pid=pid; flood->out=fds[0]; flood->relayed=0;
  return 0;
}
static void reap(Flood *flood) {
  if (!flood->command) return;
  close(flood->out); /* anything the command started gets SIGPIPE */
  kill(flood->pid,SIGTERM);
  while (waitpid(flood->pid,NULL,0)<0 && errno==EINTR) {}
  flood->command=NULL;
}
static int start(Flood *flood, const char *command, unsigned char marker) {
  struct winsize size;
  char output[64];
  if (ioctl(STDOUT_FILENO,TIOCGWINSZ,&size) || size.ws_row<3) return 1;
  reap(flood);
  flood->last_row=size.ws_row;
  int n=snprintf(output,sizeof output,"\033[2J\033[1;%dr\033[H",size.ws_row-1);
  return spawn(flood,command) || put(output,(size_t)n) || paint(flood,marker);
}
static int stop(Flood *flood, unsigned char marker) {
  static const char reset[]="\033[r\033[2J";
  reap(flood);
  return put(reset,sizeof reset-1) || paint(flood,marker);
}
/* One bounded chunk, so a key waits for at most one write to the terminal. */
static int relay(Flood *flood) {
  char bytes[4096];
  ssize_t n=read(flood->out,bytes,sizeof bytes);
  if (n<0) return errno==EINTR ? 0 : 1;
  if (n>0) { flood->relayed+=(unsigned long long)n; return put(bytes,(size_t)n); }
  if (!flood->relayed) return 1; /* respawning a failing command would spin */
  const char *command=flood->command;
  reap(flood);
  return spawn(flood,command);
}

int main(int argc, char **argv) {
  struct termios saved,raw;
  Flood flood={0};
  unsigned char marker=0;
  if (tcgetattr(STDIN_FILENO,&saved)) return 2;
  raw=saved; cfmakeraw(&raw);
  /* A flood's "\n" must reach the terminal as a line, as from a plain tty. */
  if (argc>1) raw.c_oflag|=OPOST|ONLCR;
  if (tcsetattr(STDIN_FILENO,TCSANOW,&raw)) return 3;
  int status=paint(&flood,0);
  while (!status) {
    struct pollfd fds[2]={{STDIN_FILENO,POLLIN,0},{flood.out,POLLIN,0}};
    if (poll(fds,flood.command ? 2 : 1,-1)<0) {
      if (errno==EINTR) continue;
      status=4; break;
    }
    /* Input first: under a flood both are always ready. */
    if (fds[0].revents) {
      unsigned char byte;
      ssize_t n=read(STDIN_FILENO,&byte,1);
      if (n<0 && errno==EINTR) continue;
      if (n<=0) { status=n<0 ? 4 : 0; break; }
      if (argc>1 && byte=='0') status=stop(&flood,marker);
      else if (argc>1 && byte>'0' && byte<='9') status=byte-'0'<argc ? start(&flood,argv[byte-'0'],marker) : 5;
      else { marker=byte; status=paint(&flood,byte); }
    } else if (flood.command && fds[1].revents) status=relay(&flood);
  }
  reap(&flood);
  tcsetattr(STDIN_FILENO,TCSANOW,&saved);
  return status;
}

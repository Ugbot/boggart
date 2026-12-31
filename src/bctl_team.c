/* `tmux` for the lead of an agent team in a server pane. Claude Code opens a
 * pane per teammate by running tmux; the wrapper of a lead started with --teams
 * (bctl.c) puts a script in front of the real one that runs `boggart ctl tmux`.
 * What is meant for the team's own panes goes to the pane socket, where
 * lua/bmux/teampanes.lua answers it. The rest is the real tmux's. */
#include "bctl_internal.h"
#include "uv.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <sys/stat.h>
#include <unistd.h>

int bctl_team_tmux(const char *value,const char *socket) {
  size_t n=socket ? strlen(socket) : 0;
  return n && value && !strncmp(value,socket,n) && value[n]==',';
}
/* PATH without the folder our own `tmux` is in */
static char *path_without(const char *bin) {
  const char *path=getenv("PATH");if(!path)path="/usr/bin:/bin";
  char *out=malloc(strlen(path)+1);if(!out)return NULL;
  struct stat own,info;int known=bin && !stat(bin,&own);size_t used=0;
  for(;;) {
    const char *end=strchr(path,':');size_t n=end ? (size_t)(end-path) : strlen(path);
    char directory[4096];int skip=0;
    if(known && n && n<sizeof directory) {
      memcpy(directory,path,n);directory[n]=0;
      skip=!stat(directory,&info) && info.st_dev==own.st_dev && info.st_ino==own.st_ino;
    }
    if(!skip) {
      if(used)out[used++]=':';
      memcpy(out+used,path,n);used+=n;
    }
    if(!end)break;path=end+1;
  }
  out[used]=0;return out;
}
static int real_tmux(char **argv,int ours) {
  char *path=path_without(getenv("BOGGART_TEAM_BIN"));
  if(path){setenv("PATH",path,1);free(path);}
  /* A tmux started here outlives the agent, so it is not given the team. */
  unsetenv("BOGGART_TEAM_TOKEN");unsetenv("BOGGART_TEAM_BIN");
  if(ours){unsetenv("TMUX");unsetenv("TMUX_PANE");}
  execvp("tmux",argv-1);
  if(errno==ENOENT && argv[0] && !strcmp(argv[0],"-V") && !argv[1]){puts("tmux 3.4");return 0;}
  fprintf(stderr,"tmux: %s\n",errno==ENOENT ? "not installed; here only the panes of an agent team work without it" : strerror(errno));
  return 127;
}
/* A command with no socket named is the team's when it names one of its panes,
 * or none, and is one that is about panes. `tmux send-keys -t app`, or a new
 * session, is about a tmux the agent runs for itself. */
static int about_panes(char **argv) {
  static const char *const verbs[]={"display-message","display","show-options","show","set-option","set","split-window",
    "splitw","respawn-pane","respawnp","kill-pane","killp","list-panes","lsp","select-pane","selectp","select-layout",
    "selectl","resize-pane","resizep",NULL};
  int known=0;for(int k=0;verbs[k];k++)if(argv[0] && !strcmp(argv[0],verbs[k]))known=1;
  if(!known)return 0;
  for(int i=1;argv[i] && strcmp(argv[i],"--");i++) {
    const char *t=!strcmp(argv[i],"-t") ? argv[i+1] : !strncmp(argv[i],"-t",2) ? argv[i]+2 : NULL;
    if(t)return *t=='%' || *t=='@';
  }
  return 1;
}
int bctl_tmux(char **argv) {
  const char *socket=getenv("BOGGART_SOCKET"),*pane=getenv("BOGGART_PANE_ID"),*pane_token=getenv("BOGGART_PANE_TOKEN");
  const char *team=getenv("BOGGART_TEAM_TOKEN");
  int ours=bctl_team_tmux(getenv("TMUX"),socket);
  char **command=argv;int named=0;
  if(argv[0] && !strcmp(argv[0],"-S") && argv[1]) {
    if(!socket || strcmp(argv[1],socket))return real_tmux(argv,ours);
    named=1;command=argv+2;
  }
  if(!command[0] || !ours || !team || !*team || !pane || !pane_token || (!named && !about_panes(command))) {
    if(!named)return real_tmux(argv,ours);
    fputs("tmux: this program leads no agent team here\n",stderr);return 1;
  }
  cJSON *body=cJSON_CreateObject(),*list=body ? cJSON_AddArrayToObject(body,"argv") : NULL;if(!list)return 1;
  cJSON_AddStringToObject(body,"pane",pane);cJSON_AddStringToObject(body,"pane_token",pane_token);
  cJSON_AddStringToObject(body,"team_token",team);
  char cwd[4096];size_t size=sizeof cwd;if(!uv_cwd(cwd,&size))cJSON_AddStringToObject(body,"cwd",cwd);
  for(int i=0;command[i];i++)cJSON_AddItemToArray(list,cJSON_CreateString(command[i]));
  bctl_response out={0};int status=bctl_request(socket,NULL,"/bmux/team/tmux",body,10000,&out);cJSON_Delete(body);
  cJSON *answer=out.data ? cJSON_ParseWithLength(out.data,out.length) : NULL;free(out.data);
  cJSON *text=cJSON_GetObjectItemCaseSensitive(answer,"out"),*why=cJSON_GetObjectItemCaseSensitive(answer,"err"),
    *error=cJSON_GetObjectItemCaseSensitive(answer,"error"),*code=cJSON_GetObjectItemCaseSensitive(answer,"code");
  int exit_code=status==200 && cJSON_IsNumber(code) ? code->valueint : 1;
  if(cJSON_IsString(text))fputs(text->valuestring,stdout);
  if(cJSON_IsString(why) && *why->valuestring)fprintf(stderr,"%s\n",why->valuestring);
  if(status!=200)fprintf(stderr,"tmux: %s\n",cJSON_IsString(error) ? error->valuestring : "the server of this pane did not answer");
  cJSON_Delete(answer);return exit_code;
}
#else
int bctl_team_tmux(const char *value,const char *socket) {(void)value;(void)socket;return 0;}
int bctl_tmux(char **argv) {(void)argv;fputs("tmux: agent teams need a server pane, which Windows has not\n",stderr);return 1;}
#endif

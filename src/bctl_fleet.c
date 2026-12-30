/* `boggart ctl` Fleet verbs (BMUX-39): prompt, interrupt, approve and stop an
 * agent a serve runs, and list its stored conversations, from a script. They
 * use the serve's /fleet routes over its private Unix socket, so the
 * generation, revision and capability checks a Studio action meets apply.
 *
 * The Fleet remembers one receipt per command client for as long as it lives
 * and takes 128 clients, so a client per invocation would use it up. Every
 * ctl on one socket is one client: its id and its sequence are kept in
 * BOGGART_HOME/ctl/<hash of the socket path>.json, locked while a command is
 * out. The sequence is saved before a command is sent. A ctl that dies in
 * between leaves a gap the server refuses, never a number that a different
 * command could be answered for. */
#include "bctl_internal.h"
#include "mbedtls/sha256.h"
#include "uv.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#endif
#define FLEET_LIMIT (8u*1024u*1024u)
#define PROMPT_LIMIT 16384u
#define LOCK_MS 30000
#define HOLD_MS 10000
#define POLL_MS 50
#define MAX_SEQUENCE 9007199254740000.0
void bctl_fleet_usage(void) {
  fputs("       boggart ctl [--socket SERVE] prompt [--timeout MS] AGENT TEXT|-\n"
        "       boggart ctl [--socket SERVE] interrupt|stop [--timeout MS] AGENT\n"
        "       boggart ctl [--socket SERVE] approve [--timeout MS] AGENT --pending|--request ID approve|reject\n"
        "       boggart ctl [--socket SERVE] remove [--timeout MS] AGENT|--stopped\n"
        "       boggart ctl [--socket SERVE] sessions [--limit N]\n"
        "         AGENT is a Fleet agent's id, or its name when one live agent has it\n",stderr);
}
static int usage(void){fputs("usage:\n",stderr);bctl_fleet_usage();return 2;}
static const char *str(cJSON *o,const char *k) {
  cJSON *v=cJSON_GetObjectItemCaseSensitive(o,k);return cJSON_IsString(v) ? v->valuestring : NULL;
}
static double num(cJSON *o,const char *k,double fallback) {
  cJSON *v=cJSON_GetObjectItemCaseSensitive(o,k);return cJSON_IsNumber(v) ? v->valuedouble : fallback;
}
/* Names and errors can come from an agent: no control bytes to a terminal. */
static const char *clean(const char *s,char out[256]) {
  size_t n=0;for(;s && s[n] && n<255;n++)out[n]=(unsigned char)s[n]<32 || s[n]==127 ? '?' : s[n];
  out[n]=0;return out;
}
static void failed(const char *what,int status,const bctl_response *out) {
  char text[256];cJSON *body=out->data ? cJSON_ParseWithLength(out->data,out->length) : NULL;
  if(str(body,"error"))fprintf(stderr,"bmux: %s failed (%d): %s\n",what,status,clean(str(body,"error"),text));
  else if(status<0)fprintf(stderr,"bmux: %s failed: serve socket unreachable\n",what);
  else fprintf(stderr,"bmux: %s failed (%d)\n",what,status);
  cJSON_Delete(body);
}
static cJSON *get(const char *socket,const char *path,const char *what) {
  bctl_response out={0};out.limit=FLEET_LIMIT;
  int status=bctl_request(socket,"GET",path,NULL,10000L,&out);
  cJSON *body=status==200 && out.data ? cJSON_ParseWithLength(out.data,out.length) : NULL;
  if(!body)failed(what,status,&out);
  free(out.data);return body;
}
static void print(cJSON *body){char *text=cJSON_PrintUnformatted(body);if(text){puts(text);free(text);}}

/* ---- the one command client of this socket ---- */
typedef struct {int fd;char socket[1024],host[130],client[40];double sequence;} client_state;
static void fresh(client_state *c,const char *host) {
  unsigned char r[12]={0};
  if(uv_random(NULL,NULL,r,sizeof r,0,NULL)){uint64_t t=uv_hrtime()^((uint64_t)uv_os_getpid()<<40);memcpy(r,&t,sizeof t);}
  size_t n=(size_t)snprintf(c->client,sizeof c->client,"ctl-");
  for(size_t i=0;i<sizeof r;i++)n+=(size_t)snprintf(c->client+n,sizeof c->client-n,"%02x",r[i]);
  snprintf(c->host,sizeof c->host,"%s",host);c->sequence=0;
}
#ifndef _WIN32
static int private_dir(const char *path) {
  struct stat info;
  if(mkdir(path,0700) && errno!=EEXIST)return 0;
  return !lstat(path,&info) && S_ISDIR(info.st_mode) && info.st_uid==geteuid() && !(info.st_mode&022);
}
static int open_state(const char *socket) {
  const char *base=getenv("BOGGART_HOME"),*home=getenv("HOME");char dir[2048],path[2200];int n;
  if(base && *base)n=snprintf(dir,sizeof dir,"%s",base);
  else if(home && *home)n=snprintf(dir,sizeof dir,"%s/.boggart",home);
  else return -1;
  if(n<=0 || (size_t)n+5>=sizeof dir || !private_dir(dir))return -1;
  memcpy(dir+n,"/ctl",5);if(!private_dir(dir))return -1;
  unsigned char digest[32];char hex[33];
  if(mbedtls_sha256((const unsigned char *)socket,strlen(socket),digest,0))return -1;
  for(int i=0;i<16;i++)snprintf(hex+2*i,3,"%02x",digest[i]);
  snprintf(path,sizeof path,"%s/%s.json",dir,hex);
  int fd=open(path,O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK,0600);if(fd<0)return -1;
  struct stat info;
  if(fstat(fd,&info) || !S_ISREG(info.st_mode) || info.st_uid!=geteuid() || info.st_nlink!=1 || fchmod(fd,0600)){close(fd);return -1;}
  uint64_t end=uv_hrtime()+(uint64_t)LOCK_MS*1000000u;
  while(flock(fd,LOCK_EX|LOCK_NB)) {
    if((errno!=EWOULDBLOCK && errno!=EINTR) || uv_hrtime()>=end){close(fd);return -1;}
    uv_sleep(10);
  }
  return fd;
}
#endif
/* Takes the lock. Without a usable state file the command still goes, as a
 * client of its own. */
static void load(client_state *c,const char *socket,const char *host) {
  memset(c,0,sizeof *c);c->fd=-1;snprintf(c->socket,sizeof c->socket,"%s",socket);fresh(c,host);
#ifndef _WIN32
  c->fd=open_state(socket);
  if(c->fd<0){fputs("bmux: cannot keep the command client in BOGGART_HOME/ctl; using one for this command\n",stderr);return;}
  char text[2048];ssize_t n=pread(c->fd,text,sizeof text-1,0);
  cJSON *saved=n>0 ? cJSON_ParseWithLength(text,(size_t)n) : NULL;
  const char *id=str(saved,"client_id"),*h=str(saved,"host_id"),*s=str(saved,"socket");double seq=num(saved,"sequence",-1);
  if(id && h && s && !strcmp(s,socket) && !strcmp(h,host) && *id && strlen(id)<sizeof c->client
    && strspn(id,"abcdefghijklmnopqrstuvwxyz0123456789-")==strlen(id) && seq>=0 && seq<MAX_SEQUENCE && seq==(double)(int64_t)seq) {
    snprintf(c->client,sizeof c->client,"%s",id);c->sequence=seq;
  }
  cJSON_Delete(saved);
#endif
}
static void save(client_state *c) {
#ifndef _WIN32
  if(c->fd<0)return;
  cJSON *o=cJSON_CreateObject();cJSON_AddStringToObject(o,"socket",c->socket);cJSON_AddStringToObject(o,"host_id",c->host);
  cJSON_AddStringToObject(o,"client_id",c->client);cJSON_AddNumberToObject(o,"sequence",c->sequence);
  char *text=cJSON_PrintUnformatted(o);cJSON_Delete(o);
  size_t n=text ? strlen(text) : 0;
  /* a half-written file does not parse, which starts a new client */
  if(ftruncate(c->fd,0) || !n || pwrite(c->fd,text,n,0)!=(ssize_t)n){if(ftruncate(c->fd,0)){/* the next load reads what is there */}}
  free(text);
#else
  (void)c;
#endif
}
static void unlock(int *fd) {
#ifndef _WIN32
  if(*fd>=0)close(*fd);
#endif
  *fd=-1;
}
/* Send one command: `fields` is its body without the envelope. Returns the
 * receipt, or NULL with the server's reason printed, or kept in *refused when
 * the caller asks for it (it frees). *held, when asked for, is the client's
 * lock, still taken: the caller unlocks it. A 409 without a receipt ran nothing: the
 * host restarted or this client's sequence is not the server's, so one more
 * try goes out as a new client. */
cJSON *bctl_fleet_submit(const char *socket,const char *host,const char *route,cJSON *fields,const char *what,char **refused,int *held) {
  client_state c;load(&c,socket,host);
  char path[64];snprintf(path,sizeof path,"/fleet/%s",route);
  cJSON *result=NULL;
  for(int attempt=0;attempt<2;attempt++) {
    c.sequence++;save(&c);
    cJSON *body=cJSON_Duplicate(fields,1);if(!body)break;
    cJSON_AddStringToObject(body,"host_id",c.host);cJSON_AddStringToObject(body,"client_id",c.client);
    cJSON_AddNumberToObject(body,"command_seq",c.sequence);
    bctl_response out={0};out.limit=FLEET_LIMIT;
    int status=bctl_request(socket,"POST",path,body,30000L,&out);cJSON_Delete(body);
    cJSON *answer=out.data ? cJSON_ParseWithLength(out.data,out.length) : NULL;
    cJSON *receipt=cJSON_GetObjectItemCaseSensitive(answer,"receipt");
    int consumed=cJSON_IsObject(receipt);
    if(status>=200 && status<300 && answer){result=answer;free(out.data);break;}
    if(status>=400 && status<500 && !consumed) {
      if(status==409 && !attempt) {
        cJSON *fleet=get(socket,"/fleet","Fleet read");const char *now=str(fleet,"host_id");
        if(now){fresh(&c,now);cJSON_Delete(fleet);cJSON_Delete(answer);free(out.data);continue;}
        cJSON_Delete(fleet);
      }
      c.sequence--;save(&c);  /* refused at the door: the number was not used */
    }
    if(refused && consumed && str(answer,"error"))*refused=strdup(str(answer,"error"));
    else failed(what,status,&out);
    cJSON_Delete(answer);free(out.data);break;
  }
  if(held)*held=c.fd;else unlock(&c.fd);
  return result;
}

/* ---- agents ---- */
static int ended(cJSON *row) {
  const char *s=str(row,"state");return s && (!strcmp(s,"exited") || !strcmp(s,"failed") || !strcmp(s,"stopped"));
}
static int can(cJSON *row,const char *action) {
  return cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(cJSON_GetObjectItemCaseSensitive(row,"capabilities"),action));
}
static cJSON *by_id(cJSON *fleet,const char *id) {
  cJSON *row;
  cJSON_ArrayForEach(row,cJSON_GetObjectItemCaseSensitive(fleet,"agents"))if(str(row,"id") && !strcmp(str(row,"id"),id))return row;
  return NULL;
}
/* An id, else the name of exactly one live agent. */
static cJSON *find(cJSON *fleet,const char *name) {
  cJSON *found=by_id(fleet,name),*row;int live=0,gone=0;char text[256];
  if(!found)cJSON_ArrayForEach(row,cJSON_GetObjectItemCaseSensitive(fleet,"agents")) {
    if(!str(row,"id") || !str(row,"name") || strcmp(str(row,"name"),name))continue;
    if(ended(row))gone++;else {live++;found=row;}
  }
  if(live>1){fprintf(stderr,"bmux: %d agents are named %s: use an id (GET /fleet)\n",live,clean(name,text));return NULL;}
  if(found && ended(found))gone=1;
  if(found && !ended(found))return found;
  fprintf(stderr,gone ? "bmux: agent %s has ended\n" : "bmux: unknown agent %s\n",clean(name,text));return NULL;
}
static cJSON *command(cJSON *row,const char *action) {
  cJSON *body=cJSON_CreateObject();
  cJSON_AddStringToObject(body,"agent_id",str(row,"id"));cJSON_AddNumberToObject(body,"generation",num(row,"generation",1));
  cJSON_AddStringToObject(body,"action",action);return body;
}
/* The server only relays a command; the agent answers it in its row. Waits
 * for that, or for a stopped agent to be gone. 0, or 1 with the reason. The
 * row keeps only the last few answers, so the next ctl is held back until this
 * one is read, though not for long: an agent that says nothing holds nobody. */
static int settle(const char *socket,cJSON *receipt,const char *action,uint64_t end,int *held) {
  uint64_t release=uv_hrtime()+(uint64_t)HOLD_MS*1000000u;
  const char *agent=str(receipt,"agent_id"),*id=str(receipt,"command_id");int stop=!strcmp(action,"stop");char text[256];
  if(!agent || (!id && !stop))return 0;
  for(;;) {
    cJSON *fleet=get(socket,"/fleet","Fleet read");if(!fleet)return 1;
    cJSON *row=by_id(fleet,agent),*result=cJSON_GetObjectItemCaseSensitive(row,"control_result");
    if(!row || ended(row) || num(row,"generation",1)!=num(receipt,"generation",1)) {
      cJSON_Delete(fleet);if(stop)return 0;
      fprintf(stderr,"bmux: agent ended before it answered the %s\n",action);return 1;
    }
    if(!stop) {
      cJSON *other;  /* another client's command may have been answered since */
      cJSON_ArrayForEach(other,cJSON_GetObjectItemCaseSensitive(row,"control_results"))
        if(str(other,"id") && !strcmp(str(other,"id"),id))result=other;
    }
    if(!stop && str(result,"id") && !strcmp(str(result,"id"),id)) {
      int accepted=cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(result,"accepted"));
      if(!accepted)fprintf(stderr,"bmux: agent refused the %s: %s\n",action,clean(str(result,"error") ? str(result,"error") : "no reason given",text));
      cJSON_Delete(fleet);return !accepted;
    }
    long long sent=0,last=0;
    if(!stop && sscanf(id,"command:%lld",&sent)==1 && str(result,"id") && sscanf(str(result,"id"),"command:%lld",&last)==1 && last>sent) {
      fprintf(stderr,"bmux: the agent answered the %s, but another client's command hides how\n",action);
      cJSON_Delete(fleet);return 1;
    }
    cJSON_Delete(fleet);
    if(uv_hrtime()>=end) {
      fprintf(stderr,stop ? "bmux: agent was told to %s but has not ended yet\n" : "bmux: %s was sent; the agent has not answered yet\n",action);
      return 1;
    }
    if(uv_hrtime()>=release)unlock(held);
    uv_sleep(POLL_MS);
  }
}
typedef struct {const char *agent,*text,*request,*decision;int pending,wait;long timeout;} options;
static int act(const char *socket,const char *action,const options *o) {
  uint64_t end=uv_hrtime()+(uint64_t)o->timeout*1000000u;char text[256],reason[256];
  for(;;) {
    cJSON *fleet=get(socket,"/fleet","Fleet read");if(!fleet)return 1;
    cJSON *row=find(fleet,o->agent);const char *host=str(fleet,"host_id");
    if(!row || !host){cJSON_Delete(fleet);return 1;}
    if(!can(row,action)) {
      /* an agent just launched has not reported in yet */
      int late=!o->wait || uv_hrtime()>=end;
      if(late) {
        if(!strcmp(action,"approve"))fprintf(stderr,"bmux: agent %s has no pending request\n",clean(o->agent,text));
        else fprintf(stderr,"bmux: agent %s takes no %s now (%s)\n",clean(o->agent,text),action,clean(str(row,"state"),reason));
      }
      cJSON_Delete(fleet);if(late)return 1;
      uv_sleep(POLL_MS);continue;
    }
    cJSON *body=command(row,action),*request=NULL;
    if(o->text){cJSON_AddStringToObject(body,"text",o->text);cJSON_AddNumberToObject(body,"input_revision",num(row,"input_revision",0));}
    if(o->decision) {
      request=cJSON_Duplicate(cJSON_GetObjectItemCaseSensitive(row,"request"),1);
      const char *id=o->pending ? str(request,"id") : o->request;
      cJSON_AddStringToObject(body,"request_id",id ? id : "");cJSON_AddStringToObject(body,"decision",o->decision);
    }
    char *refused=NULL;int held=-1;
    cJSON *receipt=bctl_fleet_submit(socket,host,"commands",body,action,o->text ? &refused : NULL,&held);
    cJSON_Delete(body);cJSON_Delete(fleet);
    if(!receipt) {
      unlock(&held);cJSON_Delete(request);
      /* someone typed, or the last turn began, between the read and the send */
      int again=refused && !strcmp(refused,"agent input revision changed") && uv_hrtime()<end;
      if(refused && !again)fprintf(stderr,"bmux: %s failed (409): %s\n",action,clean(refused,text));
      free(refused);if(again){uv_sleep(POLL_MS);continue;}
      return 1;
    }
    /* what was decided on, for whoever reads the script's log */
    if(request){if(o->pending)cJSON_AddItemToObject(receipt,"request",request);else cJSON_Delete(request);}
    int code=settle(socket,receipt,action,end,&held);unlock(&held);
    print(receipt);cJSON_Delete(receipt);return code;
  }
}
/* remove (POST /fleet/remove): take one ended agent, or every one, out of
 * Fleet. By name it is the one ended agent of that name: a live one is only
 * looked for to say why nothing was done. Waits for a stopped agent whose
 * process is still going away. */
static int remove_ended(const char *socket,const char *agent,uint64_t end) {
  char text[256],reason[256];cJSON *body=cJSON_CreateObject();
  if(!agent)cJSON_AddBoolToObject(body,"stopped",1);
  else {
    cJSON *fleet=get(socket,"/fleet","Fleet read");if(!fleet){cJSON_Delete(body);return 1;}
    cJSON *row=by_id(fleet,agent),*other;int live=0,gone=0;
    if(!row)cJSON_ArrayForEach(other,cJSON_GetObjectItemCaseSensitive(fleet,"agents")) {
      if(!str(other,"id") || !str(other,"name") || strcmp(str(other,"name"),agent))continue;
      if(ended(other)){gone++;row=other;}else live++;
    }
    if(!row || gone>1) {
      if(gone>1)fprintf(stderr,"bmux: %d stopped agents are named %s: use an id, or --stopped for all\n",gone,clean(agent,text));
      else fprintf(stderr,live ? "bmux: agent %s is running; stop it first\n" : "bmux: unknown agent %s\n",clean(agent,text));
      cJSON_Delete(fleet);cJSON_Delete(body);return 1;
    }
    cJSON *ids=cJSON_AddArrayToObject(body,"agent_ids");cJSON_AddItemToArray(ids,cJSON_CreateString(str(row,"id")));
    cJSON_Delete(fleet);
  }
  cJSON *all=cJSON_CreateArray(),*answer=NULL;int stopping;
  do {
    cJSON_Delete(answer);answer=NULL;
    bctl_response out={0};out.limit=FLEET_LIMIT;
    int status=bctl_request(socket,"POST","/fleet/remove",body,30000L,&out);
    if(status==200 && out.data)answer=cJSON_ParseWithLength(out.data,out.length);
    if(!answer)failed("remove",status,&out);
    free(out.data);if(!answer)break;
    cJSON *id,*row;stopping=0;
    cJSON_ArrayForEach(id,cJSON_GetObjectItemCaseSensitive(answer,"removed"))cJSON_AddItemToArray(all,cJSON_Duplicate(id,1));
    cJSON_ArrayForEach(row,cJSON_GetObjectItemCaseSensitive(answer,"kept"))
      if(str(row,"error") && !strcmp(str(row,"error"),"agent is still stopping"))stopping=1;
    if(!stopping || uv_hrtime()>=end)break;
    uv_sleep(POLL_MS);
  } while(1);
  cJSON_Delete(body);if(!answer){cJSON_Delete(all);return 1;}
  cJSON_ReplaceItemInObjectCaseSensitive(answer,"removed",all);
  cJSON *row;int kept=0;
  cJSON_ArrayForEach(row,cJSON_GetObjectItemCaseSensitive(answer,"kept")) {
    kept=1;fprintf(stderr,"bmux: %s was kept: %s\n",clean(str(row,"agent_id"),text),clean(str(row,"error"),reason));
  }
  print(answer);cJSON_Delete(answer);return kept;
}
static char *read_text(void) {
  char *text=malloc(PROMPT_LIMIT+2);if(!text)return NULL;
  size_t n=fread(text,1,PROMPT_LIMIT+1,stdin);
  if(ferror(stdin) || n>PROMPT_LIMIT || memchr(text,0,n)){free(text);fputs("bmux: a prompt is at most 16384 bytes of text\n",stderr);return NULL;}
  text[n]=0;return text;
}
int bctl_fleet_verb(const char *socket,const char *verb,int argc,char **argv,int i) {
  int prompt=!strcmp(verb,"prompt"),approve=!strcmp(verb,"approve"),sessions=!strcmp(verb,"sessions"),removing=!strcmp(verb,"remove"),all=0;
  if(!prompt && !approve && !sessions && !removing && strcmp(verb,"interrupt") && strcmp(verb,"stop"))return -1;
  options o={0};o.timeout=10000;o.wait=prompt;long limit=20;const char *positional[2];int count=0,literal=0;
  while(i<argc) {
    const char *a=argv[i++];
    int timeout=!literal && !sessions && !strcmp(a,"--timeout");
    if(timeout || (!literal && sessions && !strcmp(a,"--limit"))) {
      if(i>=argc)return usage();
      char *end=NULL;long n=strtol(argv[i],&end,10);
      if(!*argv[i] || *end || n<(timeout ? 0 : 1) || n>(timeout ? 86400000 : 1000))return usage();
      if(timeout){o.timeout=n;o.wait=1;}else limit=n;
      i++;
    }
    else if(!literal && removing && !strcmp(a,"--stopped"))all=1;
    else if(!literal && approve && !strcmp(a,"--pending"))o.pending=1;
    else if(!literal && approve && !strcmp(a,"--request")){if(i>=argc)return usage();o.request=argv[i++];}
    else if(!literal && !strcmp(a,"--"))literal=1;
    else if(!literal && a[0]=='-' && a[1])return usage();
    else if(count<2)positional[count++]=a;
    else return usage();
  }
  if(count!=(sessions || all ? 0 : prompt || approve ? 2 : 1))return usage();
  if(approve) {
    o.decision=positional[1];
    if(o.pending==(o.request!=NULL) || (strcmp(o.decision,"approve") && strcmp(o.decision,"reject")))return usage();
  }
  if(!socket || !bctl_private_socket(socket)) {
    fputs("bmux: private serve socket unavailable (set BOGGART_SERVE_SOCKET or pass --socket)\n",stderr);return 1;
  }
  if(sessions) {
    char path[64];snprintf(path,sizeof path,"/sessions?limit=%ld",limit);
    cJSON *list=get(socket,path,"session list");if(!list)return 1;
    print(list);cJSON_Delete(list);return 0;
  }
  if(removing)return remove_ended(socket,all ? NULL : positional[0],uv_hrtime()+(uint64_t)o.timeout*1000000u);
  o.agent=positional[0];char *owned=NULL;
  if(prompt) {
    o.text=positional[1];
    if(!strcmp(o.text,"-") && !literal){owned=read_text();if(!owned)return 1;o.text=owned;}
    if(!*o.text || strlen(o.text)>PROMPT_LIMIT){free(owned);fputs("bmux: a prompt is 1 to 16384 bytes of text\n",stderr);return 2;}
  }
  int code=act(socket,verb,&o);free(owned);return code;
}

/* `boggart ctl` layout verbs (BMUX-37): create, split, focus, close, rename,
 * zoom and list a serve's workspace > surface > pane hierarchy, and launch an
 * agent into a pane, from a script with no GUI. They are a thin client of the
 * serve's /layout and /fleet routes over its private Unix socket, so a script
 * edits the same hierarchy an attached Studio or cTUI shows, under the same
 * capability checks. Verb names follow cmux's where they were free, so hook
 * scripts written for it alias cleanly. */
#include "bctl_internal.h"
#include "uv.h"
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <unistd.h>
#else
#include <process.h>
#define getpid _getpid
#endif
/* The host caps a hierarchy at 512 views; its snapshot stays well under this. */
#define LAYOUT_LIMIT (4u*1024u*1024u)
#define MAX_LEAVES 512
void bctl_layout_usage(void) {
  fputs("       boggart ctl [--socket SERVE] tree [--json]\n"
        "       boggart ctl [--socket SERVE] new-workspace [--title T]\n"
        "       boggart ctl [--socket SERVE] select-workspace|close-workspace [-w WS]\n"
        "       boggart ctl [--socket SERVE] rename-workspace [-w WS] TITLE\n"
        "       boggart ctl [--socket SERVE] new-surface [-w WS] [--title T]\n"
        "       boggart ctl [--socket SERVE] select-surface|close-surface [-w WS] [-s SURFACE]\n"
        "       boggart ctl [--socket SERVE] rename-surface [-w WS] [-s SURFACE] TITLE\n"
        "       boggart ctl [--socket SERVE] new-split [SCOPE] [--terminal ID|--agent ID|--browser SESSION [--url URL]] left|right|up|down\n"
        "       boggart ctl [--socket SERVE] attach [SCOPE] --terminal ID|--agent ID|--browser SESSION [--url URL]\n"
        "       boggart ctl [--socket SERVE] focus-pane|zoom-pane|balance [SCOPE]\n"
        "       boggart ctl [--socket SERVE] swap-pane [SCOPE] TARGET_PANE\n"
        "       boggart ctl [--socket SERVE] move-view [SCOPE] [--view V] [--index N] TARGET_PANE\n"
        "       boggart ctl [--socket SERVE] resize-split [-w WS] [-s SURFACE] SPLIT RATIO\n"
        "       boggart ctl [--socket SERVE] close-view|rename-view [SCOPE] [--view V] [TITLE]\n"
        "       boggart ctl [--socket SERVE] launch [SCOPE] [--split DIR|--no-view] [--provider P] [--name N]\n"
        "                  [--cwd DIR] [--cols N] [--rows N] [--history N] [-- COMMAND [ARG...]]\n"
        "         SCOPE is [-w WS] [-s SURFACE] [-p PANE]; each defaults to the one this runs in, else the\n"
        "         selected or focused one\n",stderr);
}
static int usage(void){fputs("usage:\n",stderr);bctl_layout_usage();return 2;}
static void failed(const char *what,int status,const bctl_response *out) {
  cJSON *body=out->data ? cJSON_ParseWithLength(out->data,out->length) : NULL;
  cJSON *error=cJSON_GetObjectItemCaseSensitive(body,"error");
  if(cJSON_IsString(error))fprintf(stderr,"bmux: %s failed (%d): %s\n",what,status,error->valuestring);
  else if(status<0)fprintf(stderr,"bmux: %s failed: serve socket unreachable\n",what);
  else fprintf(stderr,"bmux: %s failed (%d)\n",what,status);
  cJSON_Delete(body);
}
/* The parsed body of a 2xx answer, else NULL after printing the server's
 * reason. A caller that passes quiet_409 handles a stale revision itself. */
static cJSON *call(const char *socket,const char *method,const char *path,cJSON *body,const char *what,int *status_out,int quiet_409) {
  bctl_response out={0};out.limit=LAYOUT_LIMIT;
  int status=bctl_request(socket,method,path,body,10000L,&out);
  if(status_out)*status_out=status;
  cJSON *result=status>=200 && status<300 && out.data ? cJSON_ParseWithLength(out.data,out.length) : NULL;
  if(!result && !(quiet_409 && status==409))failed(what,status,&out);
  free(out.data);return result;
}
static const char *str(cJSON *o,const char *k) {
  cJSON *v=cJSON_GetObjectItemCaseSensitive(o,k);return cJSON_IsString(v) ? v->valuestring : NULL;
}
static long integer(cJSON *o,const char *k) {
  cJSON *v=cJSON_GetObjectItemCaseSensitive(o,k);return cJSON_IsNumber(v) ? (long)v->valuedouble : 0;
}
static cJSON *by_id(cJSON *array,const char *id) {
  cJSON *item;if(!id)return NULL;
  cJSON_ArrayForEach(item,array){const char *s=str(item,"id");if(s && !strcmp(s,id))return item;}
  return NULL;
}
static int number(const char *text,long low,long high,long *out) {
  char *end=NULL;long value=strtol(text,&end,10);
  if(!*text || *end || value<low || value>high)return 0;*out=value;return 1;
}
static int valid_terminal(const char *id) {
  if(!id || !*id || strlen(id)>128)return 0;
  for(const char *p=id;*p;p++)if(!isalnum((unsigned char)*p) && *p!='-' && *p!='_')return 0;
  return 1;
}
typedef struct {
  const char *workspace,*surface,*view,*title,*terminal,*agent,*browser,*url,*split,*provider,*name,*cwd;
  long pane,cols,rows,history,index;int json,no_view;
  const char *positional[4];int count;char **command;int command_count;
} options;
/* What a command acts on, resolved against one snapshot. */
typedef struct {cJSON *workspace,*surface;const char *workspace_id,*surface_id;long pane;} scope;
static void leaves(cJSON *node,long *ids,int *n) {
  if(!cJSON_IsObject(node))return;
  const char *type=str(node,"type");
  if(type && !strcmp(type,"leaf")){if(*n<MAX_LEAVES)ids[(*n)++]=integer(node,"id");return;}
  leaves(cJSON_GetObjectItemCaseSensitive(node,"a"),ids,n);
  leaves(cJSON_GetObjectItemCaseSensitive(node,"b"),ids,n);
}
static cJSON *leaf_of(cJSON *node,long id) {
  if(!cJSON_IsObject(node))return NULL;
  const char *type=str(node,"type");
  if(type && !strcmp(type,"leaf"))return integer(node,"id")==id ? node : NULL;
  cJSON *found=leaf_of(cJSON_GetObjectItemCaseSensitive(node,"a"),id);
  return found ? found : leaf_of(cJSON_GetObjectItemCaseSensitive(node,"b"),id);
}
/* Does a pane show this terminal, itself or through a Fleet agent it runs? */
static int shows(cJSON *leaf,const char *terminal,cJSON *agents) {
  cJSON *view;
  cJSON_ArrayForEach(view,cJSON_GetObjectItemCaseSensitive(leaf,"views")) {
    const char *t=str(view,"terminal_id");if(t && !strcmp(t,terminal))return 1;
    cJSON *a=by_id(agents,str(view,"agent_id"));
    t=str(a,"terminal_id");if(t && !strcmp(t,terminal))return 1;
  }
  return 0;
}
/* The pane this process runs in, when it runs in one of this serve's
 * terminals and that terminal is on show. Another serve's terminal id is not
 * in this layout, so it matches nothing. */
static void caller(const char *socket,cJSON *snapshot,scope *mine) {
  memset(mine,0,sizeof *mine);
  const char *terminal=getenv("BOGGART_TERMINAL_ID");if(!terminal || !*terminal)return;
  bctl_response out={0};out.limit=LAYOUT_LIMIT;
  int status=bctl_request(socket,"GET","/fleet",NULL,10000L,&out);
  cJSON *fleet=status==200 && out.data ? cJSON_ParseWithLength(out.data,out.length) : NULL;free(out.data);
  cJSON *agents=cJSON_GetObjectItemCaseSensitive(fleet,"agents"),*w,*s;
  cJSON_ArrayForEach(w,cJSON_GetObjectItemCaseSensitive(snapshot,"workspaces"))
    cJSON_ArrayForEach(s,cJSON_GetObjectItemCaseSensitive(w,"surfaces")) {
      long ids[MAX_LEAVES];int n=0;cJSON *tree=cJSON_GetObjectItemCaseSensitive(s,"tree");leaves(tree,ids,&n);
      for(int k=0;k<n && !mine->pane;k++)if(shows(leaf_of(tree,ids[k]),terminal,agents)) {
        mine->workspace_id=str(w,"id");mine->surface_id=str(s,"id");mine->pane=ids[k];
      }
    }
  cJSON_Delete(fleet);
}
static int same(const char *a,const char *b){return a && b && !strcmp(a,b);}
enum {WORKSPACE=1,SURFACE=2,PANE=3};
/* The workspace that holds a surface: no two surfaces of a host share an id. */
static const char *workspace_of(cJSON *snapshot,const char *surface) {
  cJSON *w;cJSON_ArrayForEach(w,cJSON_GetObjectItemCaseSensitive(snapshot,"workspaces"))
    if(by_id(cJSON_GetObjectItemCaseSensitive(w,"surfaces"),surface))return str(w,"id");
  return NULL;
}
/* What was not named is where the caller runs, then what is selected. A named
 * surface names its workspace too. */
static int resolve(const char *socket,cJSON *snapshot,const options *o,int depth,scope *s) {
  memset(s,0,sizeof *s);
  scope mine={0};if(!o->workspace || !o->surface || !o->pane)caller(socket,snapshot,&mine);
  s->workspace_id=o->workspace ? o->workspace : o->surface ? workspace_of(snapshot,o->surface) : NULL;
  if(!s->workspace_id)s->workspace_id=mine.workspace_id ? mine.workspace_id : str(snapshot,"selected_workspace_id");
  s->workspace=by_id(cJSON_GetObjectItemCaseSensitive(snapshot,"workspaces"),s->workspace_id);
  if(!s->workspace) {
    if(o->workspace)fprintf(stderr,"bmux: no workspace %s (see `boggart ctl tree`)\n",o->workspace);
    else fputs("bmux: no workspace: create one with `boggart ctl new-workspace`\n",stderr);
    return 0;
  }
  if(depth<SURFACE)return 1;
  s->surface_id=o->surface ? o->surface : same(s->workspace_id,mine.workspace_id) ? mine.surface_id : str(s->workspace,"selected_surface_id");
  s->surface=by_id(cJSON_GetObjectItemCaseSensitive(s->workspace,"surfaces"),s->surface_id);
  if(!s->surface){fprintf(stderr,"bmux: no surface %s in %s\n",o->surface ? o->surface : "selected",s->workspace_id);return 0;}
  if(depth<PANE)return 1;
  s->pane=o->pane>0 ? o->pane : same(s->surface_id,mine.surface_id) ? mine.pane : integer(s->surface,"focused_pane_id");
  if(s->pane<=0){fputs("bmux: no pane: pass -p PANE\n",stderr);return 0;}
  /* Checked here so `launch` refuses before it starts a process it could not show. */
  long ids[MAX_LEAVES];int n=0;leaves(cJSON_GetObjectItemCaseSensitive(s->surface,"tree"),ids,&n);
  for(int k=0;k<n;k++)if(ids[k]==s->pane)return 1;
  fprintf(stderr,"bmux: no pane %ld in %s\n",s->pane,s->surface_id);return 0;
}
/* What a command created is what the answer has and the request's snapshot
 * did not: the host never reuses an id within one run. */
static const char *new_id(cJSON *before,cJSON *after) {
  cJSON *item;cJSON_ArrayForEach(item,after)if(!by_id(before,str(item,"id")))return str(item,"id");
  return NULL;
}
static long new_leaf(cJSON *before,cJSON *after) {
  long a[MAX_LEAVES],b[MAX_LEAVES];int na=0,nb=0;
  leaves(cJSON_GetObjectItemCaseSensitive(before,"tree"),a,&na);
  leaves(cJSON_GetObjectItemCaseSensitive(after,"tree"),b,&nb);
  for(int i=0;i<nb;i++){int seen=0;for(int k=0;k<na;k++)if(a[k]==b[i])seen=1;if(!seen)return b[i];}
  return 0;
}
static cJSON *find_surface(cJSON *snapshot,const char *workspace,const char *surface) {
  cJSON *w=by_id(cJSON_GetObjectItemCaseSensitive(snapshot,"workspaces"),workspace);
  return by_id(cJSON_GetObjectItemCaseSensitive(w,"surfaces"),surface);
}
/* A view reference: a terminal needs its live generation, read from the serve. */
static cJSON *view_of(const char *socket,const char *terminal,const char *agent,const char *browser,const char *url) {
  if(browser) {
    /* The host checks both; the session need not be running yet. */
    cJSON *view=cJSON_CreateObject();
    cJSON_AddStringToObject(view,"kind","browser");cJSON_AddStringToObject(view,"session",browser);
    if(url)cJSON_AddStringToObject(view,"url",url);
    return view;
  }
  if(agent) {
    if(!*agent || strlen(agent)>256){fputs("bmux: invalid agent id\n",stderr);return NULL;}
    cJSON *view=cJSON_CreateObject();
    cJSON_AddStringToObject(view,"kind","agent");cJSON_AddStringToObject(view,"agent_id",agent);return view;
  }
  if(!valid_terminal(terminal)){fputs("bmux: invalid terminal id\n",stderr);return NULL;}
  char path[192];snprintf(path,sizeof path,"/terminals/%s",terminal);
  cJSON *record=call(socket,"GET",path,NULL,"terminal lookup",NULL,0);if(!record)return NULL;
  long generation=integer(record,"generation");cJSON_Delete(record);
  if(generation<1){fputs("bmux: terminal has no generation\n",stderr);return NULL;}
  cJSON *view=cJSON_CreateObject();
  cJSON_AddStringToObject(view,"kind","terminal");cJSON_AddStringToObject(view,"terminal_id",terminal);
  cJSON_AddNumberToObject(view,"generation",(double)generation);return view;
}
/* Fetch, build, post. A stale revision (409) changed nothing on the host, so
 * the command is rebuilt against a fresh snapshot and sent again; any other
 * failure, including an uncertain transport one, is reported and not retried. */
static int apply(const char *socket,const char *verb,const options *o,int depth,const char *name,cJSON *extra,
                 cJSON **before_out,cJSON **after_out,scope *used) {
  int code=1;
  for(int attempt=0;attempt<4;attempt++) {
    cJSON *snapshot=call(socket,"GET","/layout",NULL,"layout read",NULL,0);if(!snapshot)break;
    scope s={0};
    if(depth && !resolve(socket,snapshot,o,depth,&s)){cJSON_Delete(snapshot);break;}
    cJSON *c=extra ? cJSON_Duplicate(extra,1) : cJSON_CreateObject();
    cJSON_AddStringToObject(c,"op",name);
    cJSON_AddStringToObject(c,"host_id",str(snapshot,"host_id") ? str(snapshot,"host_id") : "");
    cJSON_AddNumberToObject(c,"revision",(double)integer(snapshot,"revision"));
    if(depth>=WORKSPACE)cJSON_AddStringToObject(c,"workspace_id",s.workspace_id);
    if(depth>=SURFACE)cJSON_AddStringToObject(c,"surface_id",s.surface_id);
    if(depth>=PANE)cJSON_AddNumberToObject(c,"pane_id",(double)s.pane);
    /* move-view without --view moves the tab on show */
    if(!strcmp(name,"view_move") && !o->view) {
      const char *active=str(leaf_of(cJSON_GetObjectItemCaseSensitive(s.surface,"tree"),s.pane),"active_view_id");
      if(!active){fprintf(stderr,"bmux: pane %ld shows nothing to move\n",s.pane);cJSON_Delete(c);cJSON_Delete(snapshot);break;}
      cJSON_AddStringToObject(c,"view_id",active);
    }
    int status=0;cJSON *after=call(socket,NULL,"/layout/commands",c,verb,&status,1);cJSON_Delete(c);
    if(after) {
      if(used)*used=s;
      if(before_out)*before_out=snapshot;else cJSON_Delete(snapshot);
      if(after_out)*after_out=after;else cJSON_Delete(after);
      code=0;break;
    }
    cJSON_Delete(snapshot);
    if(status!=409)break;
    if(attempt==3)fprintf(stderr,"bmux: %s failed: the layout kept changing\n",verb);
  }
  cJSON_Delete(extra);return code;
}
static void print_views(cJSON *leaf) {
  const char *active=str(leaf,"active_view_id");cJSON *view;
  cJSON_ArrayForEach(view,cJSON_GetObjectItemCaseSensitive(leaf,"views")) {
    const char *id=str(view,"id"),*kind=str(view,"kind"),*title=str(view,"title");
    const char *ref=kind && !strcmp(kind,"agent") ? str(view,"agent_id")
      : kind && !strcmp(kind,"browser") ? str(view,"session") : str(view,"terminal_id");
    printf("  %s%s %s:%s%s%s",active && id && !strcmp(active,id) ? "*" : "",id ? id : "?",kind ? kind : "?",ref ? ref : "?",
      title ? " " : "",title ? title : "");
  }
}
static void print_node(cJSON *node,int depth,long focused,long zoomed) {
  if(!cJSON_IsObject(node))return;
  const char *type=str(node,"type");long id=integer(node,"id");
  printf("%*s",depth*2,"");
  if(type && !strcmp(type,"leaf")) {
    printf("pane %ld%s%s",id,id==focused ? " focused" : "",id==zoomed ? " zoomed" : "");print_views(node);putchar('\n');return;
  }
  cJSON *divider=cJSON_GetObjectItemCaseSensitive(node,"divider");
  printf("split %ld %s %.2f\n",id,type ? type : "?",cJSON_IsNumber(divider) ? divider->valuedouble : 0.5);
  print_node(cJSON_GetObjectItemCaseSensitive(node,"a"),depth+1,focused,zoomed);
  print_node(cJSON_GetObjectItemCaseSensitive(node,"b"),depth+1,focused,zoomed);
}
/* One line per node so a script can grep it; --json is the exact snapshot. */
static int tree(const char *socket,int json) {
  cJSON *snapshot=call(socket,"GET","/layout",NULL,"layout read",NULL,0);if(!snapshot)return 1;
  if(json){char *text=cJSON_PrintUnformatted(snapshot);if(text){puts(text);free(text);}cJSON_Delete(snapshot);return 0;}
  const char *selected=str(snapshot,"selected_workspace_id");cJSON *w;
  cJSON_ArrayForEach(w,cJSON_GetObjectItemCaseSensitive(snapshot,"workspaces")) {
    const char *id=str(w,"id"),*sel=str(w,"selected_surface_id");
    printf("%s workspace %s %s\n",selected && id && !strcmp(selected,id) ? "*" : "-",id ? id : "?",str(w,"title") ? str(w,"title") : "");
    cJSON *s;
    cJSON_ArrayForEach(s,cJSON_GetObjectItemCaseSensitive(w,"surfaces")) {
      const char *sid=str(s,"id");
      printf("  %s surface %s %s\n",sel && sid && !strcmp(sel,sid) ? "*" : "-",sid ? sid : "?",str(s,"title") ? str(s,"title") : "");
      print_node(cJSON_GetObjectItemCaseSensitive(s,"tree"),2,integer(s,"focused_pane_id"),integer(s,"zoomed_pane_id"));
    }
  }
  cJSON_Delete(snapshot);return 0;
}
static int direction(const char *d) {
  return d && (!strcmp(d,"left") || !strcmp(d,"right") || !strcmp(d,"up") || !strcmp(d,"down"));
}
/* Place a view: into the scoped pane, or into a new split beside it. Prints
 * the pane that shows it. */
/* The ids live in a snapshot that is freed here, so the caller gets copies. */
typedef struct {char workspace[160],surface[160];long pane;} placed;
static int place(const char *socket,const options *o,cJSON *view,const char *split,placed *out) {
  cJSON *extra=cJSON_CreateObject();cJSON_AddItemToObject(extra,"view",view);
  if(split)cJSON_AddStringToObject(extra,"direction",split);
  cJSON *before=NULL,*after=NULL;scope s;
  int code=apply(socket,split ? "split" : "attach",o,PANE,split ? "pane_split" : "view_add",extra,&before,&after,&s);
  if(code)return code;
  long pane=s.pane;
  if(split)pane=new_leaf(find_surface(before,s.workspace_id,s.surface_id),find_surface(after,s.workspace_id,s.surface_id));
  snprintf(out->workspace,sizeof out->workspace,"%s",s.workspace_id);snprintf(out->surface,sizeof out->surface,"%s",s.surface_id);
  out->pane=pane;cJSON_Delete(before);cJSON_Delete(after);
  if(pane<=0){fputs("bmux: the split's new pane was not found\n",stderr);return 1;}
  return 0;
}
/* Launch through the Fleet, so the agent is a server-owned runtime with a
 * terminal, then show it in a pane. The launch envelope wants a client id and
 * a sequence; one invocation sends one launch, so the pid and a clock make
 * the pair unique without state on disk. */
static int launch(const char *socket,const options *o) {
  const char *provider=o->provider ? o->provider : o->command_count ? "custom" : "boggart";
  if((o->split && !direction(o->split)) || (o->split && o->no_view))return usage();
  cJSON *snapshot=call(socket,"GET","/layout",NULL,"layout read",NULL,0);if(!snapshot)return 1;
  scope s;
  if(!o->no_view && !resolve(socket,snapshot,o,PANE,&s)){cJSON_Delete(snapshot);return 1;}
  cJSON *body=cJSON_CreateObject();
  cJSON_AddStringToObject(body,"host_id",str(snapshot,"host_id") ? str(snapshot,"host_id") : "");cJSON_Delete(snapshot);
  char client[64];snprintf(client,sizeof client,"ctl-%ld-%llx",(long)getpid(),(unsigned long long)(uv_hrtime()&0xffffffffffull));
  cJSON_AddStringToObject(body,"client_id",client);cJSON_AddNumberToObject(body,"command_seq",1);
  cJSON_AddStringToObject(body,"provider",provider);
  if(o->name)cJSON_AddStringToObject(body,"name",o->name);
  if(o->cwd)cJSON_AddStringToObject(body,"cwd",o->cwd);
  if(o->cols)cJSON_AddNumberToObject(body,"cols",(double)o->cols);
  if(o->rows)cJSON_AddNumberToObject(body,"rows",(double)o->rows);
  if(o->history>=0)cJSON_AddNumberToObject(body,"history",(double)o->history);
  if(o->command_count) {
    cJSON_AddStringToObject(body,"cmd",o->command[0]);
    cJSON *args=cJSON_AddArrayToObject(body,"args");
    for(int k=1;k<o->command_count;k++)cJSON_AddItemToArray(args,cJSON_CreateString(o->command[k]));
  }
  cJSON *receipt=call(socket,NULL,"/fleet/launch",body,"launch",NULL,0);cJSON_Delete(body);
  if(!receipt)return 1;
  int code=0;
  if(!o->no_view) {
    /* The agent view, not the bare terminal: the pane then follows the agent
     * (its attention, its relaunches) as a Fleet view does in Studio. */
    const char *agent=str(receipt,"agent_id");placed at;
    cJSON *view=agent ? view_of(socket,NULL,agent,NULL,NULL) : NULL;
    code=view ? place(socket,o,view,o->split,&at) : 1;
    if(!code) {
      cJSON_AddStringToObject(receipt,"workspace_id",at.workspace);
      cJSON_AddStringToObject(receipt,"surface_id",at.surface);
      cJSON_AddNumberToObject(receipt,"pane_id",(double)at.pane);
    } else fputs("bmux: the agent was launched but is not shown in a pane\n",stderr);
  }
  char *text=cJSON_PrintUnformatted(receipt);if(text){puts(text);free(text);}
  cJSON_Delete(receipt);return code;
}
int bctl_layout_verb(const char *socket,const char *verb,int argc,char **argv,int i) {
  static const char *const verbs[]={"tree","new-workspace","select-workspace","rename-workspace","close-workspace",
    "new-surface","select-surface","rename-surface","close-surface","new-split","attach","focus-pane","zoom-pane",
    "swap-pane","move-view","resize-split","close-view","rename-view","balance","launch",NULL};
  int known=0;for(int k=0;verbs[k];k++)if(!strcmp(verb,verbs[k]))known=1;
  if(!known)return -1;
  options o={0};o.history=-1;
  while(i<argc) {
    const char *a=argv[i++];
    if(!strcmp(a,"--")){if(strcmp(verb,"launch") || i>=argc)return usage();o.command=&argv[i];o.command_count=argc-i;break;}
    int takes=!strcmp(a,"-w") || !strcmp(a,"--workspace") || !strcmp(a,"-s") || !strcmp(a,"--surface")
      || !strcmp(a,"-p") || !strcmp(a,"--pane") || !strcmp(a,"--view") || !strcmp(a,"--title") || !strcmp(a,"--terminal")
      || !strcmp(a,"--agent") || !strcmp(a,"--browser") || !strcmp(a,"--url") || !strcmp(a,"--split") || !strcmp(a,"--provider") || !strcmp(a,"--name") || !strcmp(a,"--cwd")
      || !strcmp(a,"--cols") || !strcmp(a,"--rows") || !strcmp(a,"--history")
      || !strcmp(a,"--index");
    if(takes) {
      if(i>=argc)return usage();const char *v=argv[i++];
      if(!strcmp(a,"-w") || !strcmp(a,"--workspace"))o.workspace=v;
      else if(!strcmp(a,"-s") || !strcmp(a,"--surface"))o.surface=v;
      else if(!strcmp(a,"-p") || !strcmp(a,"--pane")){if(!number(v,1,1L<<30,&o.pane))return usage();}
      else if(!strcmp(a,"--view"))o.view=v;
      else if(!strcmp(a,"--title"))o.title=v;
      else if(!strcmp(a,"--terminal"))o.terminal=v;
      else if(!strcmp(a,"--agent"))o.agent=v;
      else if(!strcmp(a,"--browser"))o.browser=v;
      else if(!strcmp(a,"--url"))o.url=v;
      else if(!strcmp(a,"--split"))o.split=v;
      else if(!strcmp(a,"--provider"))o.provider=v;
      else if(!strcmp(a,"--name"))o.name=v;
      else if(!strcmp(a,"--cwd"))o.cwd=v;
      else if(!strcmp(a,"--cols")){if(!number(v,1,4096,&o.cols))return usage();}
      else if(!strcmp(a,"--rows")){if(!number(v,1,4096,&o.rows))return usage();}
      else if(!strcmp(a,"--index")){if(!number(v,1,4096,&o.index))return usage();}
      else if(!number(v,0,100000,&o.history))return usage();
    }
    else if(!strcmp(a,"--json"))o.json=1;
    else if(!strcmp(a,"--no-view"))o.no_view=1;
    else if(o.count<4)o.positional[o.count++]=a;
    else return usage();
  }
  if(!socket || !bctl_private_socket(socket)) {
    fputs("bmux: private serve socket unavailable (set BOGGART_SERVE_SOCKET or pass --socket)\n",stderr);return 1;
  }
  if(!strcmp(verb,"tree")){if(o.count)return usage();return tree(socket,o.json);}
  if(!strcmp(verb,"launch")){if(o.count)return usage();return launch(socket,&o);}
  if(!strcmp(verb,"new-workspace")) {
    if(o.count)return usage();
    cJSON *extra=cJSON_CreateObject();cJSON_AddStringToObject(extra,"title",o.title ? o.title : "Workspace");
    cJSON *before=NULL,*after=NULL;
    if(apply(socket,verb,&o,0,"workspace_create",extra,&before,&after,NULL))return 1;
    const char *id=new_id(cJSON_GetObjectItemCaseSensitive(before,"workspaces"),cJSON_GetObjectItemCaseSensitive(after,"workspaces"));
    if(id)puts(id);cJSON_Delete(before);cJSON_Delete(after);return id ? 0 : 1;
  }
  if(!strcmp(verb,"new-surface")) {
    if(o.count)return usage();
    cJSON *extra=cJSON_CreateObject();cJSON_AddStringToObject(extra,"title",o.title ? o.title : "Surface");
    cJSON *before=NULL,*after=NULL;scope s;
    if(apply(socket,verb,&o,WORKSPACE,"surface_create",extra,&before,&after,&s))return 1;
    cJSON *wb=by_id(cJSON_GetObjectItemCaseSensitive(before,"workspaces"),s.workspace_id);
    cJSON *wa=by_id(cJSON_GetObjectItemCaseSensitive(after,"workspaces"),s.workspace_id);
    const char *id=new_id(cJSON_GetObjectItemCaseSensitive(wb,"surfaces"),cJSON_GetObjectItemCaseSensitive(wa,"surfaces"));
    if(id)puts(id);cJSON_Delete(before);cJSON_Delete(after);return id ? 0 : 1;
  }
  if(!strcmp(verb,"new-split") || !strcmp(verb,"attach")) {
    int split=!strcmp(verb,"new-split"),shown=!!o.terminal+!!o.agent+!!o.browser;
    if(o.count!=(split ? 1 : 0) || (split && !direction(o.positional[0])) || shown>1 || (!split && !shown) || (o.url && !o.browser))return usage();
    long pane=0;
    if(shown) {
      cJSON *view=view_of(socket,o.terminal,o.agent,o.browser,o.url);if(!view)return 1;
      placed at;if(place(socket,&o,view,split ? o.positional[0] : NULL,&at))return 1;
      pane=at.pane;
    } else {
      cJSON *extra=cJSON_CreateObject();cJSON_AddStringToObject(extra,"direction",o.positional[0]);
      cJSON *before=NULL,*after=NULL;scope s;
      if(apply(socket,verb,&o,PANE,"pane_split",extra,&before,&after,&s))return 1;
      pane=new_leaf(find_surface(before,s.workspace_id,s.surface_id),find_surface(after,s.workspace_id,s.surface_id));
      cJSON_Delete(before);cJSON_Delete(after);
      if(pane<=0){fputs("bmux: the split's new pane was not found\n",stderr);return 1;}
    }
    printf("%ld\n",pane);return 0;
  }
  /* The rest change something and print nothing. */
  if(!strcmp(verb,"resize-split")) {
    /* SPLIT and RATIO are what `tree` prints for it: the first child's share. */
    long split;char *end=NULL;double ratio=o.count==2 ? strtod(o.positional[1],&end) : 0;
    if(o.count!=2 || o.pane || !number(o.positional[0],1,1L<<30,&split) || end==o.positional[1] || *end || !(ratio>=0.01 && ratio<=0.99))return usage();
    cJSON *extra=cJSON_CreateObject();cJSON_AddNumberToObject(extra,"split_id",(double)split);cJSON_AddNumberToObject(extra,"ratio",ratio);
    return apply(socket,verb,&o,SURFACE,"split_resize",extra,NULL,NULL,NULL);
  }
  static const struct {const char *verb,*op;int depth,titled;} plain[]={
    {"select-workspace","workspace_select",WORKSPACE,0},{"rename-workspace","workspace_rename",WORKSPACE,1},
    {"close-workspace","workspace_remove",WORKSPACE,0},{"select-surface","surface_select",SURFACE,0},
    {"rename-surface","surface_rename",SURFACE,1},{"close-surface","surface_remove",SURFACE,0},
    {"focus-pane","pane_focus",PANE,0},{"zoom-pane","pane_zoom",PANE,0},{"swap-pane","pane_swap",PANE,0},
    {"move-view","view_move",PANE,0},
    {"close-view","view_close",PANE,0},{"rename-view","view_rename",PANE,1},{"balance","balance",SURFACE,0},{NULL,NULL,0,0}};
  for(int k=0;plain[k].verb;k++) {
    if(strcmp(verb,plain[k].verb))continue;
    int move=!strcmp(plain[k].op,"view_move"),swap=move || !strcmp(plain[k].op,"pane_swap");
    if(o.count!=(plain[k].titled || swap ? 1 : 0) || (o.index && !move))return usage();
    /* Selecting by id must name it: the default would select what is selected. */
    if((!strcmp(plain[k].op,"workspace_select") && !o.workspace) || (!strcmp(plain[k].op,"surface_select") && !o.surface)
      || (!strcmp(plain[k].op,"pane_focus") && !o.pane))return usage();
    cJSON *extra=cJSON_CreateObject();
    if(plain[k].titled)cJSON_AddStringToObject(extra,"title",o.positional[0]);
    if(swap){long target;if(!number(o.positional[0],1,1L<<30,&target)){cJSON_Delete(extra);return usage();}
      cJSON_AddNumberToObject(extra,"target_pane_id",(double)target);}
    if(o.index)cJSON_AddNumberToObject(extra,"index",(double)o.index);
    if(o.view && (!strcmp(plain[k].op,"view_close") || !strcmp(plain[k].op,"view_rename") || !strcmp(plain[k].op,"pane_focus") || move))
      cJSON_AddStringToObject(extra,"view_id",o.view);
    return apply(socket,verb,&o,plain[k].depth,plain[k].op,extra,NULL,NULL,NULL);
  }
  return usage();
}

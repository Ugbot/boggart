/* `boggart ctl browser` (BMUX-50): the agent's browser verbs from a shell.
 * It speaks the serve's /browser routes over its private Unix socket, so a
 * script drives the same named sessions an agent in that serve does, gets
 * the same element refs, and prints the same text the agent's tool returns
 * (the route's "text" field), or the whole answer with --json. */
#include "bctl_internal.h"
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
/* A snapshot of a large page is the biggest answer; a page load can take the
 * browser's own 30 s wait, so the request allows a little more. */
#define BROWSER_LIMIT (4u*1024u*1024u)
#define BROWSER_TIMEOUT_MS 45000L
void bctl_browser_usage(void) {
  fputs("       boggart ctl [--socket SERVE] browser [--session NAME] [--json] list\n"
        "       boggart ctl [--socket SERVE] browser [--session NAME] [--json] open|navigate [--remote HOST] [URL]\n"
        "       boggart ctl [--socket SERVE] browser [--session NAME] [--json] snapshot [-i]\n"
        "       boggart ctl [--socket SERVE] browser [--session NAME] [--json] click REF | fill REF TEXT | type [REF] TEXT | press KEY\n"
        "       boggart ctl [--socket SERVE] browser [--session NAME] [--json] back | forward | reload | info\n"
        "       boggart ctl [--socket SERVE] browser [--session NAME] [--json] eval JS | console [--clear] | network [--clear]\n"
        "       boggart ctl [--socket SERVE] browser [--session NAME] [--json] screenshot PATH | close\n",stderr);
}
static int usage(void){fputs("usage:\n",stderr);bctl_browser_usage();return 2;}
static int valid_session(const char *s) {
  if(!s || !*s || strlen(s)>64)return 0;
  for(const char *p=s;*p;p++)if(!isalnum((unsigned char)*p) && *p!='-' && *p!='_' && *p!='.')return 0;
  return 1;
}
static void print_answer(const bctl_response *out,int json) {
  cJSON *body=out->data ? cJSON_ParseWithLength(out->data,out->length) : NULL;
  cJSON *text=cJSON_GetObjectItemCaseSensitive(body,"text");
  if(json || !cJSON_IsString(text)) {
    if(out->data)fwrite(out->data,1,out->length,stdout);fputc('\n',stdout);
  } else {
    fputs(text->valuestring,stdout);
    size_t n=strlen(text->valuestring);if(!n || text->valuestring[n-1]!='\n')fputc('\n',stdout);
  }
  cJSON_Delete(body);
}
/* The server's own reason: which ref is stale, what the page threw. */
static void failed(const char *action,int status,const bctl_response *out) {
  cJSON *body=out->data ? cJSON_ParseWithLength(out->data,out->length) : NULL;
  cJSON *error=cJSON_GetObjectItemCaseSensitive(body,"error");
  if(cJSON_IsString(error))fprintf(stderr,"bmux: browser %s failed (%d): %s\n",action,status,error->valuestring);
  else if(status<0)fprintf(stderr,"bmux: browser %s failed: serve socket unreachable\n",action);
  else fprintf(stderr,"bmux: browser %s failed (%d)\n",action,status);
  cJSON_Delete(body);
}
int bctl_browser_verb(const char *socket,const char *verb,int argc,char **argv,int i) {
  if(strcmp(verb,"browser"))return -1;
  const char *session="default",*remote=NULL,*positional[3];int json=0,interactive=0,clear=0,count=0;
  while(i<argc) {
    const char *a=argv[i++];
    if(!strcmp(a,"--session") || !strcmp(a,"--remote")) {
      if(i>=argc)return usage();
      if(!strcmp(a,"--session"))session=argv[i++];else remote=argv[i++];
    }
    else if(!strcmp(a,"--json"))json=1;
    else if(!strcmp(a,"-i") || !strcmp(a,"--interactive"))interactive=1;
    else if(!strcmp(a,"--clear"))clear=1;
    else if(!strcmp(a,"--")){while(i<argc){if(count>=3)return usage();positional[count++]=argv[i++];}}
    else if(count<3)positional[count++]=a;
    else return usage();
  }
  if(!count || !valid_session(session))return usage();
  if(!socket || !bctl_private_socket(socket)) {
    fputs("bmux: private serve socket unavailable (set BOGGART_SERVE_SOCKET or pass --socket)\n",stderr);return 1;
  }
  const char *action=positional[0];int args=count-1;
  bctl_response out={0};out.limit=BROWSER_LIMIT;int status;
  if(!strcmp(action,"list")) {
    if(args)return usage();
    status=bctl_request(socket,"GET","/browser",NULL,5000L,&out);
    if(status==200){if(out.data)fwrite(out.data,1,out.length,stdout);fputc('\n',stdout);free(out.data);return 0;}
    failed(action,status,&out);free(out.data);return 1;
  }
  cJSON *body=cJSON_CreateObject();if(!body)return 1;
  int ok=1;
  if(!strcmp(action,"open") || !strcmp(action,"navigate")) {
    ok=args<=1;if(ok && args)cJSON_AddStringToObject(body,"url",positional[1]);
    if(remote)cJSON_AddStringToObject(body,"remote",remote);
  }
  else if(!strcmp(action,"snapshot")){ok=!args;if(interactive)cJSON_AddBoolToObject(body,"interactive",1);}
  else if(!strcmp(action,"click")){ok=args==1;if(ok)cJSON_AddStringToObject(body,"ref",positional[1]);}
  else if(!strcmp(action,"fill")) {
    ok=args==2;if(ok){cJSON_AddStringToObject(body,"ref",positional[1]);cJSON_AddStringToObject(body,"text",positional[2]);}
  }
  else if(!strcmp(action,"type")) {
    /* agent-browser's order: the ref first when there is one */
    ok=args==1 || args==2;
    if(args==2){cJSON_AddStringToObject(body,"ref",positional[1]);cJSON_AddStringToObject(body,"text",positional[2]);}
    else if(args==1)cJSON_AddStringToObject(body,"text",positional[1]);
  }
  else if(!strcmp(action,"press")){ok=args==1;if(ok)cJSON_AddStringToObject(body,"key",positional[1]);}
  else if(!strcmp(action,"eval")){ok=args==1;if(ok)cJSON_AddStringToObject(body,"js",positional[1]);}
  else if(!strcmp(action,"console") || !strcmp(action,"network")){ok=!args;if(clear)cJSON_AddBoolToObject(body,"clear",1);}
  else if(!strcmp(action,"screenshot")){ok=args==1;if(ok)cJSON_AddStringToObject(body,"path",positional[1]);}
  else if(!strcmp(action,"close") || !strcmp(action,"back") || !strcmp(action,"forward")
    || !strcmp(action,"reload") || !strcmp(action,"info"))ok=!args;
  else ok=0;
  if(!ok){cJSON_Delete(body);return usage();}
  char path[160];snprintf(path,sizeof path,"/browser/%s/%s",session,action);
  status=bctl_request(socket,"POST",path,body,BROWSER_TIMEOUT_MS,&out);cJSON_Delete(body);
  if(status==200){print_answer(&out,json);free(out.data);return 0;}
  failed(action,status,&out);free(out.data);return 1;
}

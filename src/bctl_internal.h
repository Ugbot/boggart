#ifndef BOGGART_BCTL_INTERNAL_H
#define BOGGART_BCTL_INTERNAL_H
#include <stddef.h>
#include "cJSON.h"
/* limit 0 keeps the 64 KiB default; screen pages need more (a cell is ~130 JSON bytes). */
typedef struct {char *data;size_t length,limit;} bctl_response;
/* An unauthenticated Unix socket is only trusted when it and its directory are ours alone. */
int bctl_private_socket(const char *path);
/* method NULL: POST with a body, GET without. Returns the HTTP status or -1. */
int bctl_request(const char *socket,const char *method,const char *path,cJSON *body,long timeout_ms,bctl_response *out);
/* Terminal verbs over the serve socket; returns -1 when verb is not one of them. */
int bctl_terminal_verb(const char *socket,const char *verb,int argc,char **argv,int i);
void bctl_terminal_usage(void);
/* Layout and launch verbs over the serve socket (BMUX-37); -1 when verb is not one of them. */
int bctl_layout_verb(const char *socket,const char *verb,int argc,char **argv,int i);
void bctl_layout_usage(void);
/* Browser verbs over the serve socket (BMUX-50); -1 when verb is not "browser". */
int bctl_browser_verb(const char *socket,const char *verb,int argc,char **argv,int i);
void bctl_browser_usage(void);
/* `tmux` for an agent team's lead (bctl_team.c); argv[-1] is the verb's own. */
int bctl_tmux(char **argv);
/* Is this value of TMUX the team's of the pane whose socket this is? */
int bctl_team_tmux(const char *value,const char *socket);
/* Fleet verbs over the serve socket (BMUX-39); -1 when verb is not one of them. */
int bctl_fleet_verb(const char *socket,const char *verb,int argc,char **argv,int i);
void bctl_fleet_usage(void);
/* Sends one Fleet command (route "launch" or "commands") as this socket's one
 * command client; fields is the body without its envelope. NULL when refused. */
cJSON *bctl_fleet_submit(const char *socket,const char *host,const char *route,cJSON *fields,const char *what,char **refused,int *held);
#endif

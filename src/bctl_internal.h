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
#endif

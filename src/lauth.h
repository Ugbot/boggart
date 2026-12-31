/* lauth.h -- limits shared by the credential store (src/lauth.c) and the C
 * code that reads named secrets out of it (src/lhttp.c, src/lmcp.c). */
#ifndef BOGGART_LAUTH_H
#define BOGGART_LAUTH_H

#include <stddef.h>

/* Room for one named secret's value, NUL included. Larger than an API key
 * needs because OAuth tokens live here too (lua/mcpoauth.lua), and identity
 * providers that put group claims in a JWT issue access tokens of several
 * KiB. Every buffer that receives a secret is sized from this, so raising it
 * here is the whole change. */
#define BOGGART_SECRET_MAX 16384

int boggart_auth_secret(const char *name, char *out, size_t n);

/* A store connection is about to be closed, by the thread that opened it:
 * src/lauth.c may be reading the credential registry through it. */
struct sqlite3;
void boggart_auth_store_closing(struct sqlite3 *h);

#endif

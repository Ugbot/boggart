#ifndef BOGGART_LJAIL_H
#define BOGGART_LJAIL_H
/* `boggart jail --profile <json> [--print] -- argv...` (src/ljail.c). */
int boggart_jail_main(int argc, char **argv);
/* The OS containment backend this build has: "seatbelt", or NULL for none. */
const char *boggart_jail_backend(void);
#endif

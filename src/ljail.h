#ifndef BOGGART_LJAIL_H
#define BOGGART_LJAIL_H
/* `boggart jail --profile <json> [--print] -- argv...` (src/ljail.c). */
int boggart_jail_main(int argc, char **argv);
/* `boggart exec-limits [--cpu=N] [--as=N] [--nofile=N] [--fsize=N] -- argv...`. */
int boggart_limits_main(int argc, char **argv);
/* The OS containment backend this build and kernel have: "seatbelt",
 * "landlock", or NULL for none. */
const char *boggart_jail_backend(void);
/* The Landlock ABI version the kernel offers (0 off Linux or without it). */
int boggart_jail_abi(void);
#endif

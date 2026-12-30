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
/* 1 when the peer of a connected Unix socket runs in a sandbox this process is
 * not in, so it is not to be taken for the user whose uid it has. owner_dir is
 * the folder the serve's tokens are kept in. */
int boggart_jail_peer(int fd, const char *owner_dir);
#endif

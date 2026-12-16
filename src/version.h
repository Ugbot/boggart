#ifndef BOGGART_VERSION_H
#define BOGGART_VERSION_H

/* The one place the version lives. Both front ends (src/boggart.c and
 * studio/src/main.c) include this, so the CLI and the studio can never report
 * different versions -- a drift the core-parity check (tools/parity.cmake) would
 * otherwise catch at build time. Bump the base here on release.
 *
 * boggart-build.h is generated at configure time by cmake/BuildIdentity.cmake
 * (BMUX-169): the core commit, whether the tree was dirty, the store schema,
 * and the suffix that makes BOGGART_VERSION name the build, e.g.
 * "0.2.0+9a0304b" or "0.2.0+9a0304b-dirty". */
#define BOGGART_VERSION_BASE "0.2.0"

#include "boggart-build.h"

#define BOGGART_VERSION BOGGART_VERSION_BASE BOGGART_VERSION_SUFFIX

#endif

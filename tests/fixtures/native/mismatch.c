/* Native extension fixture: built against an ABI the host does not speak
 * (FIXTURE_ABI, set per target in CMakeLists.txt). Its init aborts the
 * process, so the suite only survives if the host refuses the library
 * before calling it. */
#include "boggart_extension.h"

#include <stdlib.h>

BOGGART_EXT_EXPORT const uint32_t boggart_extension_abi = FIXTURE_ABI;

BOGGART_EXT_EXPORT int boggart_extension_init(const boggart_ext_host *host,
                                              boggart_ext_plugin *p, char **err,
                                              size_t *err_len) {
  (void)host; (void)p; (void)err; (void)err_len;
  abort();
}

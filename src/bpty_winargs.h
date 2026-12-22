#ifndef BOGGART_BPTY_WINARGS_H
#define BOGGART_BPTY_WINARGS_H
#include <stddef.h>

/* String rules for the Windows ConPTY backend (src/bpty_win.c). They are pure
 * UTF-8 work with no Windows API, so they compile and are tested on every
 * platform: the quoting rules are where a Windows port silently breaks
 * arguments, and no Windows runner exists to catch it.
 *
 * Both return 0 or a negative libuv error. Output is malloc'd and owned by
 * the caller. */

/* Join argv into one command line that CommandLineToArgvW and the MSVC
 * runtime split back into the same argv. argv[0] is parsed with simpler rules
 * (quotes toggle, backslashes are literal), so a quote in it is rejected with
 * UV_EINVAL rather than producing a different program name. */
int bpty_win_command_line(char *const *argv, char **out);

/* Build a CreateProcess environment block: NUL-separated KEY=value entries
 * ending in an empty entry, sorted by name case-insensitively as Windows
 * requires. base is the parent environment; overrides (at most 64) replace
 * entries whose names match case-insensitively, since Windows names are case
 * insensitive. TERM, COLORTERM and BOGGART_AGENT_CHANNEL_* are always the
 * terminal's own, matching the POSIX transport. length includes both final
 * NULs. */
int bpty_win_environment_block(char *const *base, char *const *overrides, char **out, size_t *length);
#endif

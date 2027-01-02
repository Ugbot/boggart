/* boggart.c -- entry point.
 *
 * The C core is deliberately dumb: it builds a Lua state, exposes three
 * capability libraries (http, sys, and the boggart table with the embedded
 * default scripts), parses argv into boggart.mode/args, then hands control to
 * the embedded `boot` module. Everything interesting -- the agent loop, tools,
 * memory, the overlay/mutability system -- is Lua.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#else
#include <io.h>
#endif

#include "uv.h"
#include "bogpaths.h"
#include "termctl.h"
#include "lua.h"
#include "bogcrash.h"
#include "bctl.h"
#include "ljail.h"
#include "bext.h"
#include "bpty.h"
#include "lauxlib.h"
#include "lualib.h"

#include "embedded.h"

#include "version.h"
#include "bogversion.h"

int luaopen_boggart_http(lua_State *L);
void boggart_http_shutdown(lua_State *L); /* src/lhttp.c: close raw uv handles before lua_close */
void boggart_serve_shutdown(lua_State *L);
void boggart_terminal_shutdown(lua_State *L);
void boggart_transport_shutdown(lua_State *L);
void boggart_channel_shutdown(lua_State *L);
void boggart_channel_quiesce(lua_State *L);
int luaopen_boggart_channel(lua_State *L);
void boggart_station_shutdown(lua_State *L); /* src/lstation.c: same doctrine for the ZMQ polls */
void boggart_zmq_shutdown(lua_State *L); /* src/lzmq.c: every ZMQ watch (station included) */
int luaopen_boggart_zmq(lua_State *L); /* src/lzmq.c: ZeroMQ sockets + msgpack */
int luaopen_boggart_sys(lua_State *L);
int luaopen_boggart_db(lua_State *L);
int luaopen_boggart_mining_parser(lua_State *L);
int luaopen_boggart_repo(lua_State *L); /* src/lrepo.c: semantic data API */
int luaopen_boggart_swarm(lua_State *L);
int luaopen_boggart_mcp(lua_State *L);
int luaopen_boggart_auth(lua_State *L);
int luaopen_boggart_worker(lua_State *L); /* src/lworker.c: OS worker threads */
int luaopen_boggart_git(lua_State *L);
int luaopen_boggart_bus(lua_State *L); /* src/lbus.c: pub/sub + work-queue fabric */
int luaopen_boggart_term(lua_State *L); /* src/lterm.c: REPL completion (CLI only) */
int luaopen_boggart_termctl(lua_State *L); /* src/ltermctl.c: full-screen cTUI (CLI only) */
int luaopen_boggart_voice(lua_State *L); /* src/lvoice.c: native voice input (opt-in) */
int luaopen_boggart_station(lua_State *L); /* src/lstation.c: LLM Station ZMQ client (opt-in) */
int luaopen_boggart_json(lua_State *L);
int luaopen_boggart_hash(lua_State *L);
int luaopen_boggart_terminal(lua_State *L);
int luaopen_boggart_work(lua_State *L);     /* src/lwork.c: C work on the threadpool */
int luaopen_boggart_obs(lua_State *L);      /* src/obsring.c: per-thread observation rings */
int luaopen_boggart_frame(lua_State *L);    /* src/lframe.c: frame scheduling on uv_check */
int luaopen_boggart_fileview(lua_State *L); /* src/lview.c: lazy file views */    /* src/lhash.c: SHA-256 in C */    /* src/ljson.c: JSON + UTF-8 in C (lua/json.lua uses it) */
int luaopen_boggart_serve(lua_State *L); /* src/lserve.c: the inbound control surface (HTTP+SSE) */
int luaopen_boggart_webpush(lua_State *L); /* src/lwebpush.c: encrypt a Web Push message */
int luaopen_boggart_typesafe(lua_State *L); /* src/ltypesafe.c: TypeSafe System One codec (typed judge) */
int luaopen_boggart_planner(lua_State *L);  /* src/lplanner.c: GOAP + HTN planner core */
void boggart_voice_shutdown(void); /* src/lvoice.c: free the warm whisper ctx before exit */
lua_State *boggart_newstate(void);       /* src/lmem.c: counts real bytes */
void boggart_open_mem(lua_State *L);
int luaopen_luv(lua_State *L);          /* vendored luv: libuv bindings for Lua */
int luaopen_boggart_extension(lua_State *L); /* src/lextension.c: native extensions */
/* Generated from BOGGART_EXTRA_MODULES (CMakeLists.txt): out-of-tree C
 * modules, put in package.preload. Empty in a default build. */
void boggart_open_extra_modules(lua_State *L);

/* boggart.embedded(name) -> source string | nil */
static int l_embedded(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  size_t len = 0;
  const char *src = boggart_embedded_get(name, &len);
  if (!src) { lua_pushnil(L); return 1; }
  lua_pushlstring(L, src, len);
  return 1;
}

/* boggart.embedded_names() -> { name, ... } */
static int l_embedded_names(lua_State *L) {
  size_t n = boggart_embedded_count();
  lua_createtable(L, (int)n, 0);
  for (size_t i = 0; i < n; i++) {
    lua_pushstring(L, boggart_embedded_name(i));
    lua_rawseti(L, -2, (int)i + 1);
  }
  return 1;
}

static void push_argv(lua_State *L, int argc, char **argv, int from) {
  lua_newtable(L);
  int j = 0;
  for (int i = from; i < argc; i++) {
    lua_pushstring(L, argv[i]);
    lua_rawseti(L, -2, ++j);
  }
}

/* `boggart acp` (lua/acp.lua): stdout carries JSON-RPC and nothing else. main
 * moves the real stdout to a private descriptor before any Lua runs and
 * points fd 1 at stderr, so a stray print -- from Lua, a C library, a banner --
 * lands on stderr instead of corrupting the protocol stream. The descriptor
 * is handed to Lua as boggart.acp_fd. -1 when not in acp mode. */
static int acp_out_fd = -1;

static void acp_isolate_stdout(void) {
  fflush(stdout);
#ifdef _WIN32
  acp_out_fd = _dup(1);
  if (acp_out_fd >= 0) _dup2(2, 1);
#else
  acp_out_fd = dup(1);
  if (acp_out_fd >= 0) {
    /* a tool's child process must not hold the protocol stream open */
    (void)fcntl(acp_out_fd, F_SETFD, FD_CLOEXEC);
    dup2(2, 1);
  }
#endif
}

/* The first words C itself dispatches. An extension may not register a mode
 * under one of these: C would never hand it over, so the registration would
 * be a mode that silently never runs. Exported as boggart.builtin_subcommands
 * so lua/modes.lua refuses them from the same list. Keep in step with the
 * strcmp chain in configure() and the special cases in main(). */
static const char *const BUILTIN_SUBCOMMANDS[] = {
  "init", "swarm", "doctor", "serve", "bmux", "models", "tracker", "story",
  "config", "mcp", "connect", "service", "thread", "threads", "acp", "ctl", "review", "build",
  "keys", "update", "uninstall", "ssh", "store", "sessions", "test", "export", "role", "team",
  "auth", "jail", "exec-limits", "extension-host", NULL
};

static int is_builtin_subcommand(const char *w) {
  for (int k = 0; BUILTIN_SUBCOMMANDS[k]; k++)
    if (strcmp(w, BUILTIN_SUBCOMMANDS[k]) == 0) return 1;
  return 0;
}

/* The flags the loop in configure() understands, with how many words each
 * takes: "value" (always the next word), "optional" (the next word unless it
 * starts with '-') or "none". Exported as boggart.core_flags so Lua can parse
 * an extension mode's argv without taking a core flag's value for a
 * positional argument. C never guesses the arity of a flag it does not know. */
static const struct { const char *name; const char *arity; } CORE_FLAGS[] = {
  { "--headless", "none" }, { "--eval", "value" }, { "--reset", "optional" },
  { "--resume", "optional" }, { "-p", "value" }, { "--prompt", "value" },
  { "--model", "value" }, { "--effort", "value" }, { "--context-window", "value" },
  { "--max-output", "value" }, { "--max-rounds", "value" }, { "--memory", "value" }, { "--port", "value" },
  { "--host", "value" }, { "--token", "value" }, { "--socket", "value" },
  { "--bmux-session", "value" }, { "--output-format", "value" }, { "--tui", "none" },
  { "--role", "value" }, { "--deadline", "value" }, { "--perm", "value" }, { "--sandbox", "value" },
  { "--sandbox-network", "value" }, { "--safe", "none" }, { "--plain", "none" }, { "--no-color", "none" },
  { "--background", "none" }, { "--help", "none" }, { "-h", "none" }, { NULL, NULL }
};

#ifndef BOGGART_DEFAULT_EXTENSIONS
#define BOGGART_DEFAULT_EXTENSIONS ""
#endif

/* The extension hooks' view of the command line (lua/modes.lua, lua/ext.lua):
 * the raw words, the first bare word, the reserved words and flag arities. */
static void push_cli_tables(lua_State *L, int argc, char **argv) {
  push_argv(L, argc, argv, 1);       lua_setfield(L, -2, "argv");
  if (argc > 1 && argv[1][0] != '-') {
    lua_pushstring(L, argv[1]);      lua_setfield(L, -2, "subcommand");
  }
  lua_newtable(L);
  for (int k = 0; BUILTIN_SUBCOMMANDS[k]; k++) {
    lua_pushstring(L, BUILTIN_SUBCOMMANDS[k]);
    lua_rawseti(L, -2, k + 1);
  }
  lua_setfield(L, -2, "builtin_subcommands");
  lua_newtable(L);
  for (int k = 0; CORE_FLAGS[k].name; k++) {
    lua_pushstring(L, CORE_FLAGS[k].arity);
    lua_setfield(L, -2, CORE_FLAGS[k].name);
  }
  lua_setfield(L, -2, "core_flags");
  lua_pushstring(L, BOGGART_DEFAULT_EXTENSIONS);
  lua_setfield(L, -2, "default_extensions");
}

/* Set by main() when --safe came before a verb: `boggart --safe test`. The
 * verb is only looked for as the first word, so main() takes the flag off the
 * front and this carries it. */
static int safe_before_verb = 0;

/* Parse argv into fields on the boggart table (already on top of stack). */
static void configure(lua_State *L, int argc, char **argv) {
  const char *mode = "repl";
  const char *eval_file = NULL;
  const char *reset_target = NULL;
  const char *prompt = NULL;
  const char *model = NULL;
  int resume = 0;
  int tui = 0;
  int plain = 0; /* --plain: forces tui off below */
  const char *resume_id = NULL;
  int consumed = argc; /* index after which remaining args go to boggart.args */
  int prompt_index = 0; /* argv index of a bare-word prompt, 0 when none */

  int i = 1;
  if (i < argc && argv[i][0] != '-') {
    if (strcmp(argv[i], "init") == 0) { mode = "init"; i++; }
    else if (strcmp(argv[i], "swarm") == 0) { mode = "swarm"; i++; }
    else if (strcmp(argv[i], "doctor") == 0) { mode = "doctor"; i++; }
    /* `boggart serve` -- run as a service with the control plane up (see
     * src/lserve.c for why the socket is C and lua/control.lua for the routes).
     * The port/host/token are read in Lua from flags or the environment; C only
     * needs to know which mode this is. */
    else if (strcmp(argv[i], "serve") == 0) {
      /* `boggart serve pair|tokens ...` -- pairing links and scoped serve
       * tokens (lua/servetokens.lua, BMUX-217): a command, not a listener;
       * the words after it are Lua's. */
      if (i + 1 < argc && (strcmp(argv[i + 1], "pair") == 0 || strcmp(argv[i + 1], "tokens") == 0)) {
        mode = "servetokens"; consumed = ++i; i = argc;
      } else { mode = "serve"; i++; }
    }
    /* `boggart bmux [ls | rename OLD NEW | kill NAME]` (BMUX-325): the words
     * after it go to Lua in boggart.args; --socket/--token are still read here. */
    else if (strcmp(argv[i], "bmux") == 0) { mode = "bmux"; consumed = ++i; }
    /* `boggart models [list|import|export|refresh] [arg]` -- the model catalog.
     * Everything after the subcommand is handed to Lua verbatim in
     * boggart.args, because what those words MEAN is lua/catalog.lua's
     * business, not this parser's. */
    else if (strcmp(argv[i], "models") == 0) { mode = "models"; consumed = ++i; }
    /* `boggart sessions [list | export [id] ...]` -- stored sessions from a
     * shell (lua/sessexport.lua, BBENCH-30). Its --format/--out are the verb's. */
    else if (strcmp(argv[i], "sessions") == 0) { mode = "sessions"; consumed = ++i; i = argc; }
    /* `boggart tracker ...` -- the built-in tracker from a shell or CI job
     * (lua/tracker_cli.lua). Like models, the words after it are Lua's. */
    else if (strcmp(argv[i], "tracker") == 0) { mode = "tracker"; consumed = ++i; }
    /* `boggart test ...` -- the project's declared builds and suites
     * (lua/testrun/cli.lua, docs/testrun.md): the verdict as the exit code,
     * no agent session. Only the bare word: `boggart "test the parser"` is one
     * argv that is not "test", and stays a prompt. Its flags are the verb's. */
    else if (strcmp(argv[i], "test") == 0) { mode = "test"; consumed = ++i; i = argc; }
    /* `boggart story ...` -- the story layer (lua/story/cli.lua, the story module). */
    else if (strcmp(argv[i], "story") == 0) { mode = "story"; consumed = ++i; }
    /* `boggart thread ...` -- the thread loop from a shell (lua/threadcli.lua,
     * BMUX-190). Every word after it is the verb's: its --socket, --token,
     * --model and -p mean what docs/thread-cli.md says, not what they mean to
     * a REPL run, so the flag loop below does not see them. */
    /* `boggart config ...` -- the thread defaults by layer (lua/threadconfig.lua,
     * BMUX-215): list, get, explain, set, unset. Its --repo is the verb's. */
    else if (strcmp(argv[i], "config") == 0) { mode = "config"; consumed = ++i; i = argc; }
    /* `boggart mcp ...` -- boggart as a stdio MCP server (lua/mcpserve.lua,
     * BTEAM-57). Its --protocol/--allow/--timeout are the verb's. Before this,
     * `boggart mcp` was a one-shot prompt reading "mcp". */
    else if (strcmp(argv[i], "mcp") == 0) {
      /* `boggart mcp servers|approve|deny|secret|auth ...` -- the MCP
       * servers boggart connects as a client (lua/mcpcli.lua, BPROJ-11/12,
       * BMUX-224): a command, not the stdio server. */
      if (i + 1 < argc && (strcmp(argv[i + 1], "servers") == 0 || strcmp(argv[i + 1], "approve") == 0
          || strcmp(argv[i + 1], "deny") == 0 || strcmp(argv[i + 1], "secret") == 0
          || strcmp(argv[i + 1], "auth") == 0)) {
        mode = "mcpconfig"; consumed = ++i; i = argc;
      } else { mode = "mcp"; consumed = ++i; i = argc; }
    }
    /* `boggart connect <url|socket> <verb>` -- a client of a running serve
     * (lua/connect.lua, BTEAM-21). Its flags are the verb's. */
    else if (strcmp(argv[i], "connect") == 0) { mode = "connect"; consumed = ++i; i = argc; }
    /* `boggart ssh HOST` -- a remote serve's Bmux workspace over an ssh
     * socket forward (lua/sshroute.lua, BMUX-56). Its flags are the verb's. */
    else if (strcmp(argv[i], "ssh") == 0) { mode = "ssh"; consumed = ++i; i = argc; }
    /* `boggart service install|status|uninstall` -- serve as a launchd or
     * systemd user service (lua/service.lua, BMUX-218). Its flags are the verb's. */
    else if (strcmp(argv[i], "service") == 0) { mode = "service"; consumed = ++i; i = argc; }
    /* `boggart ctl hooks setup|remove [--dir DIR]` -- the persistent agent
     * wrapper set (lua/agenthooks.lua, BMUX-47). Every other ctl verb is
     * native and never reaches this parser (see main). */
    else if (strcmp(argv[i], "ctl") == 0 && i + 1 < argc && strcmp(argv[i + 1], "hooks") == 0) {
      mode = "hooks"; i += 2; consumed = i; i = argc;
    }
    else if (strcmp(argv[i], "thread") == 0 || strcmp(argv[i], "threads") == 0) {
      mode = "thread"; consumed = ++i; i = argc;
    }
    /* `boggart export --role R [--dir D]` -- a role as SKILL.md files, an
     * AGENTS.md section and a .mcp.json (lua/portable.lua, BTEAM-71). Its
     * flags are the verb's. */
    else if (strcmp(argv[i], "export") == 0) { mode = "export"; consumed = ++i; i = argc; }
    /* `boggart role list|show|create|add|remove|set|delete` -- role bundles
     * over the catalog (lua/roles.lua, BTEAM-69). Its flags are the verb's. */
    else if (strcmp(argv[i], "role") == 0) { mode = "role"; consumed = ++i; i = argc; }
    /* `boggart team list|join|leave|mine|artifacts|share|move` -- teams and
     * the repository's team artifacts (lua/access.lua, lua/moot.lua,
     * BTEAM-70, BTEAM-9). Its flags are the verb's. */
    else if (strcmp(argv[i], "team") == 0) { mode = "team"; consumed = ++i; i = argc; }
    /* `boggart auth github` -- a GitHub token into the credential store,
     * read from stdin (lua/githubauth.lua, BTEAM-55). Its flags are its own. */
    else if (strcmp(argv[i], "auth") == 0) { mode = "authcli"; consumed = ++i; i = argc; }
    /* `boggart acp` -- an Agent Client Protocol agent on stdio (lua/acp.lua,
     * BTEAM-59). Its words are its own, like thread's. */
    else if (strcmp(argv[i], "acp") == 0) { mode = "acp"; consumed = ++i; i = argc; }
    /* `boggart review <pr>` -- a pull request reviewed and the findings posted
     * as one GitHub review (lua/prreview.lua, BTEAM-13). Its --model, --json
     * and --help are the verb's. */
    else if (strcmp(argv[i], "review") == 0) { mode = "review"; consumed = ++i; i = argc; }
    /* `boggart update [--check|--rollback|--list]` and `boggart uninstall`
     * -- releases from a feed, switched atomically (lua/update.lua, BMUX-173).
     * Only alone or followed by a flag: `boggart update the readme` is a
     * prompt, as `boggart "test the parser"` is. Their flags are the verb's. */
    else if ((strcmp(argv[i], "update") == 0 || strcmp(argv[i], "uninstall") == 0)
             && (i + 1 >= argc || argv[i + 1][0] == '-')) {
      mode = argv[i][0] == 'u' && argv[i][1] == 'p' ? "update" : "uninstall";
      consumed = ++i; i = argc;
    }
    /* `boggart store snapshots | restore <file>` -- the copies taken before a
     * schema migration (lua/storesnap.lua, BMUX-171). Only alone, before one
     * of its verbs or a flag: `boggart store this in memory` is a prompt. */
    else if (strcmp(argv[i], "store") == 0
             && (i + 1 >= argc || argv[i + 1][0] == '-' || strcmp(argv[i + 1], "snapshots") == 0
                 || strcmp(argv[i + 1], "restore") == 0 || strcmp(argv[i + 1], "help") == 0)) {
      mode = "store"; consumed = ++i; i = argc;
    }
    /* `boggart build <issue>` -- an issue worked to a pull request with green
     * CI: worktree, agent, verify, PR, CI fix rounds (lua/build.lua,
     * BTEAM-14). Its --model, --json and --help are the verb's. */
    else if (strcmp(argv[i], "build") == 0) { mode = "build"; consumed = ++i; i = argc; }
    /* `boggart keys list` -- every bound key for the studio and the bmux cTUI
     * (lua/keyslist.lua, BMUX-216). Only alone, before "list" or before a
     * flag: `boggart keys to the castle` stays a prompt. */
    else if (strcmp(argv[i], "keys") == 0
             && (i + 1 >= argc || argv[i + 1][0] == '-' || strcmp(argv[i + 1], "list") == 0)) {
      mode = "keys"; consumed = ++i; i = argc;
    }
  }
  for (; i < argc; i++) {
    const char *a = argv[i];
    if (strcmp(a, "--headless") == 0) {
      mode = "headless";
    } else if (strcmp(a, "--eval") == 0 && i + 1 < argc) {
      mode = "eval"; eval_file = argv[++i];
    } else if (strcmp(a, "--reset") == 0) {
      mode = "reset";
      if (i + 1 < argc && argv[i + 1][0] != '-') reset_target = argv[++i];
      else reset_target = "";
    } else if (strcmp(a, "--resume") == 0) {
      resume = 1;
      if (i + 1 < argc && argv[i + 1][0] != '-') resume_id = argv[++i];
    } else if ((strcmp(a, "-p") == 0 || strcmp(a, "--prompt") == 0) && i + 1 < argc) {
      if (strcmp(mode, "headless") != 0 && strcmp(mode, "swarm") != 0) mode = "oneshot";
      prompt = argv[++i];
    } else if (strcmp(a, "--model") == 0 && i + 1 < argc) {
      model = argv[++i];
    } else if ((strcmp(a, "--effort") == 0 || strcmp(a, "--context-window") == 0
                || strcmp(a, "--max-output") == 0 || strcmp(a, "--max-rounds") == 0
                || strcmp(a, "--memory") == 0) && i + 1 < argc) {
      /* Session settings for a run with nobody to type /effort: set as raw
       * strings on boggart.effort / .context_window / .max_output / .max_rounds /
       * .memory.
       * lua/runflags.lua validates them and owns what they mean. */
      const char *field = strcmp(a, "--effort") == 0 ? "effort"
                        : strcmp(a, "--context-window") == 0 ? "context_window"
                        : strcmp(a, "--memory") == 0 ? "memory"
                        : strcmp(a, "--max-rounds") == 0 ? "max_rounds"
                        : "max_output";
      lua_pushstring(L, argv[++i]);
      lua_setfield(L, -2, field);
    } else if ((strcmp(a, "--port") == 0 || strcmp(a, "--host") == 0
                || strcmp(a, "--token") == 0 || strcmp(a,"--socket")==0 || strcmp(a,"--bmux-session")==0) && i + 1 < argc) {
      /* Serve options, set straight onto the boggart table as
       * boggart.port / .host / .token. C splits the words; lua/control.lua
       * decides what they mean and whether they are allowed. */
      lua_pushstring(L, argv[i] + 2);
      lua_pushstring(L, argv[i + 1]);
      lua_rawset(L, -3);
      i++;
    } else if ((strcmp(a, "--sandbox") == 0 || strcmp(a, "--sandbox-network") == 0) && i + 1 < argc) {
      /* The OS jail for bash and sys.exec: raw words on boggart.sandbox /
       * .sandbox_network; lua/jail.lua says which are valid. */
      lua_pushstring(L, argv[++i]);
      lua_setfield(L, -2, strcmp(a, "--sandbox") == 0 ? "sandbox" : "sandbox_network");
    } else if (strcmp(a, "--output-format") == 0 && i + 1 < argc) {
      /* text | json | stream-json for -p / --headless (BTEAM-56). C passes
       * the word on; lua/turnevents.lua decides whether it is one. */
      lua_pushstring(L, argv[++i]);
      lua_setfield(L, -2, "output_format");
    } else if (strcmp(a, "--deadline") == 0 && i + 1 < argc) {
      /* Wall-clock bound on a -p / --headless json or stream-json run
       * (BTEAM-65): a raw word on boggart.deadline; lua/turnevents.lua says
       * whether it is a number of seconds. */
      lua_pushstring(L, argv[++i]);
      lua_setfield(L, -2, "deadline");
    } else if (strcmp(a, "--perm") == 0 && i + 1 < argc) {
      /* The permission mode of this run: a raw word on boggart.perm;
       * lua/perm.lua says whether it is one. */
      lua_pushstring(L, argv[++i]);
      lua_setfield(L, -2, "perm");
    } else if (strcmp(a, "--role") == 0 && i + 1 < argc) {
      /* Run the session as a role bundle (BTEAM-69): a raw word on
       * boggart.role; lua/roles.lua says whether there is one. */
      lua_pushstring(L, argv[++i]);
      lua_setfield(L, -2, "role");
    } else if (strcmp(a, "--tui") == 0) {
      tui = 1;
    } else if (strcmp(a, "--no-color") == 0 || strcmp(a, "--plain") == 0) {
      /* Through the environment, not a field on boggart: every colour
       * decision (util.color_ok, termrender, isocline, child boggarts)
       * already reads NO_COLOR, so one setting reaches them all. --plain
       * goes further: no spinner, status row or logo either, as when piped
       * (docs/tui-quality.md 10.2/10.7) -- for screenshots and logs. */
      uv_os_setenv("NO_COLOR", "1");
      if (a[2] == 'p') { uv_os_setenv("BOGGART_PLAIN", "1"); plain = 1; }
    } else if (strcmp(a, "--background") == 0) {
      /* Lower the process's scheduling priority at start-up (lua/priority.lua). */
      lua_pushboolean(L, 1);
      lua_setfield(L, -2, "background");
    } else if (strcmp(a, "--safe") == 0) {
      /* Boot with no overlay Lua and no extensions (lua/ext.lua, boot.lua).
       * Any mode: it is for recovering whichever one will not start. */
      lua_pushboolean(L, 1);
      lua_setfield(L, -2, "safe");
    } else if (strcmp(a, "--") == 0) {
      consumed = i + 1;
      /* `boggart -- review the auth code`: what follows is the prompt, whatever
       * its first word (docs/be-driven.md). The words are joined with spaces;
       * the registry keeps the joined string alive. */
      if (strcmp(mode, "repl") == 0 && i + 1 < argc) {
        luaL_Buffer b;
        luaL_buffinit(L, &b);
        for (int k = i + 1; k < argc; k++) {
          if (k > i + 1) luaL_addchar(&b, ' ');
          luaL_addstring(&b, argv[k]);
        }
        luaL_pushresult(&b);
        prompt = lua_tostring(L, -1);
        lua_setfield(L, LUA_REGISTRYINDEX, "boggart.prompt_words");
        mode = "oneshot"; prompt_index = i + 1;
      }
      break;
    } else if (a[0] != '-') {
      /* a bare argument is a one-shot prompt (repl) or the task (swarm) */
      if (strcmp(mode, "repl") == 0) { mode = "oneshot"; prompt = a; prompt_index = i; }
      else if (strcmp(mode, "swarm") == 0 && prompt == NULL) { prompt = a; prompt_index = i; }
    }
    /* Any other flag is not C's. Its arity is unknown here, so the next word
     * is left alone; lua/modes.lua re-reads boggart.argv and decides whether
     * it is a flag an extension declared or one to warn about. */
  }

  if (safe_before_verb) { lua_pushboolean(L, 1); lua_setfield(L, -2, "safe"); }
  /* The full-screen UI has no plain form; --plain asks for the line one. */
  if (plain) tui = 0;
  lua_pushstring(L, mode);           lua_setfield(L, -2, "mode");
  if (eval_file)    { lua_pushstring(L, eval_file);    lua_setfield(L, -2, "eval_file"); }
  if (reset_target) { lua_pushstring(L, reset_target); lua_setfield(L, -2, "reset_target"); }
  if (prompt)       { lua_pushstring(L, prompt);       lua_setfield(L, -2, "prompt"); }
  if (model)        { lua_pushstring(L, model);        lua_setfield(L, -2, "model"); }
  lua_pushboolean(L, resume);        lua_setfield(L, -2, "resume");
  lua_pushboolean(L, tui);           lua_setfield(L, -2, "tui");
  if (acp_out_fd >= 0) { lua_pushinteger(L, acp_out_fd); lua_setfield(L, -2, "acp_fd"); }
  if (resume_id)    { lua_pushstring(L, resume_id);    lua_setfield(L, -2, "resume_id"); }
  push_argv(L, argc, argv, consumed);  lua_setfield(L, -2, "args");
  /* Indexes are into boggart.argv (argv[1] is 1). */
  if (prompt_index > 0) { lua_pushinteger(L, prompt_index); lua_setfield(L, -2, "prompt_index"); }
  push_cli_tables(L, argc, argv);
}

static void register_boggart(lua_State *L, int argc, char **argv) {
  /* http, sys libs */
  luaL_requiref(L, "http", luaopen_boggart_http, 0);
  lua_setglobal(L, "http");
  luaL_requiref(L, "sys", luaopen_boggart_sys, 0);
  lua_setglobal(L, "sys");
  luaL_requiref(L, "db", luaopen_boggart_db, 0);
  lua_setglobal(L, "db");
  luaL_requiref(L, "mining_parser", luaopen_boggart_mining_parser, 0); lua_pop(L, 1);
  luaL_requiref(L, "repo", luaopen_boggart_repo, 0);
  lua_setglobal(L, "repo");
  luaL_requiref(L, "swarm", luaopen_boggart_swarm, 0);
  lua_setglobal(L, "swarm");
  luaL_requiref(L, "mcp", luaopen_boggart_mcp, 0);
  lua_setglobal(L, "mcp");
  luaL_requiref(L, "auth", luaopen_boggart_auth, 0);
  lua_setglobal(L, "auth");
  luaL_requiref(L, "worker", luaopen_boggart_worker, 0);
  lua_setglobal(L, "worker");
  luaL_requiref(L, "git", luaopen_boggart_git, 0);
  lua_setglobal(L, "git");
  luaL_requiref(L, "bus", luaopen_boggart_bus, 0);
  lua_setglobal(L, "bus");
  luaL_requiref(L, "serve", luaopen_boggart_serve, 0);
  lua_setglobal(L, "serve");
  luaL_requiref(L, "term", luaopen_boggart_term, 0);
  lua_setglobal(L, "term");
  luaL_requiref(L, "tc", luaopen_boggart_termctl, 0);
  lua_setglobal(L, "tc");
  luaL_requiref(L, "voice", luaopen_boggart_voice, 0);
  lua_setglobal(L, "voice");
  luaL_requiref(L, "json_c", luaopen_boggart_json, 0);
  lua_pop(L, 1);   /* package.loaded.json_c; lua/json.lua picks it up */
  luaL_requiref(L, "hash_c", luaopen_boggart_hash, 0); lua_pop(L, 1);   /* src/lhash.c: sha256 */
  luaL_requiref(L, "webpush_c", luaopen_boggart_webpush, 0); lua_pop(L, 1); /* src/lwebpush.c: lua/webpush.lua uses it */
  luaL_requiref(L, "fileview", luaopen_boggart_fileview, 0); lua_pop(L, 1);   /* src/lview.c: lazy file views */
  luaL_requiref(L, "work_c", luaopen_boggart_work, 0); lua_pop(L, 1);       /* src/lwork.c: sys.work's C side */
  luaL_requiref(L, "planner_c", luaopen_boggart_planner, 0); lua_pop(L, 1); /* src/lplanner.c: lua/goap.lua + lua/htn.lua use it */
  luaL_requiref(L, "obs", luaopen_boggart_obs, 0); lua_setglobal(L, "obs"); /* src/obsring.c */
  luaL_requiref(L, "frame", luaopen_boggart_frame, 0); lua_pop(L, 1);      /* src/lframe.c: require("frame") */
  luaL_requiref(L, "terminal", luaopen_boggart_terminal, 0); lua_pop(L, 1);
  luaL_requiref(L, "agent_channel", luaopen_boggart_channel, 0); lua_pop(L, 1);
  luaL_requiref(L, "zmq", luaopen_boggart_zmq, 0);
  lua_setglobal(L, "zmq");
  luaL_requiref(L, "station", luaopen_boggart_station, 0);
  lua_setglobal(L, "station");
  luaL_requiref(L, "typesafe_core", luaopen_boggart_typesafe, 0); /* package.loaded name differs so require("typesafe") reaches lua/typesafe.lua */
  lua_setglobal(L, "typesafe");

  lua_getglobal(L, "package");
  lua_getfield(L, -1, "preload");
  /* luv, as require("uv"). Preload rather than a global: opening it creates a
   * uv_loop_t for this lua_State, which a headless one-shot run has no use
   * for. Everything asynchronous -- spawn, pipes, timers, async wakeups --
   * goes through this, in Lua, where the agent can rewrite it. */
  lua_pushcfunction(L, luaopen_luv);
  lua_setfield(L, -2, "uv");
  /* Native extensions, preloaded: nothing is dlopen'd until a caller asks. */
  lua_pushcfunction(L, luaopen_boggart_extension);
  lua_setfield(L, -2, "extension_c");
  lua_pop(L, 2);
  boggart_open_extra_modules(L);

  /* the boggart table */
  lua_newtable(L);
  lua_pushstring(L, BOGGART_VERSION);      lua_setfield(L, -2, "version");
  bog_version_push_build(L);
  lua_pushcfunction(L, l_embedded);        lua_setfield(L, -2, "embedded");
  lua_pushcfunction(L, l_embedded_names);  lua_setfield(L, -2, "embedded_names");
  configure(L, argc, argv);
  lua_setglobal(L, "boggart");
}

static int msghandler(lua_State *L) {
  const char *msg = lua_tostring(L, 1);
  if (msg == NULL) msg = "(non-string error)";
  luaL_traceback(L, L, msg, 1);
  return 1;
}

/* --version and --help are answered here and nowhere else: they must work when
 * the data directory is unwritable, the store is corrupt, or there is no home
 * directory at all -- which is exactly when someone is running them. They
 * therefore touch no disk and never reach boot.lua. */
static int core_help_printed = 0;

static void print_core_help(void) {
      core_help_printed = 1;
      printf(
        "boggart %s -- a self-modifying coding agent\n\n"
        "usage:\n"
        "  boggart                    interactive REPL (may spawn a fleet)\n"
        "  boggart --tui              full-screen chat: transcript + agents pane\n"
        "  boggart \"<prompt>\"         one-shot; -p \"<prompt>\" or `-- <words>` when it starts\n"
        "                             with a command's name\n"
        "  boggart --headless         read the prompt from stdin\n"
        "  boggart swarm \"<task>\"     swarm mode (coordinator; --tui watches it full-screen)\n"
        "  boggart serve              run as a service: control plane + webhooks\n"
        "                             (boggart serve --help)\n"
        "  boggart service <command>  keep a serve running as a user service: install,\n"
        "                             status, uninstall\n"
        "  boggart thread <command>   threads on their own worktrees: list, new,\n"
        "                             prompt, diff, approve, commit, push, ...\n"
        "                             (boggart thread --help; boggart threads is the same)\n"
        "  boggart mcp [--allow t,..]  serve allow-listed tools over MCP on stdio\n"
        "                             (boggart mcp --help)\n"
        "  boggart connect <url|sock> <verb>  drive a running serve: health, sessions,\n"
        "                             transcript, prompt, model, events, hook\n"
        "  boggart bmux --socket PATH  attach the Bmux terminal workspace\n"
        "                             (boggart bmux --help)\n"
        "  boggart ssh HOST           attach a serve's Bmux workspace on HOST over ssh,\n"
        "                             starting the serve there if none answers\n"
        "                             (boggart ssh --help)\n"
        "  boggart ctl [args]         native BMUX shell control (`ctl --help`)\n"
        "  boggart models [cmd]       the model catalog: list, import, export, refresh\n"
        "  boggart sessions [cmd]     stored sessions: list, export [id] [--format md|json] [--out f]\n"
        "  boggart tracker [args]     the built-in tracker (for scripts and CI; `tracker help`)\n"
        "  boggart test [args]        run boggart.tests.lua; exit 0 pass, 1 fail, 2 inconclusive, 3 infra\n"
        "  boggart story [args]       the story layer: books, chapters, style checks (`story help`)\n"
        "  boggart config [cmd]       thread defaults by layer: list, explain KEY, set, unset\n"
        "  boggart role [cmd]         role bundles of skills and tools: list, show, create, ...\n"
        "  boggart team [cmd]         teams and what they share: list, join, share, ...\n"
        "  boggart export --role <r>  a role as SKILL.md, AGENTS.md and .mcp.json files\n"
        "  boggart auth github        store a GitHub token, read from stdin\n"
        "  boggart acp                an Agent Client Protocol agent on stdio (Zed, t3code)\n"
        "  boggart review <pr>        review a GitHub PR, post the findings as line comments\n"
        "                             (boggart review --help)\n"
        "  boggart update [--check]   install the newest release from the feed;\n"
        "                             --rollback, --list (boggart update --help)\n"
        "  boggart uninstall          remove the install, keep BOGGART_HOME (--purge --yes)\n"
        "  boggart store snapshots    store copies taken before a schema migration;\n"
        "                             store restore <file> brings one back\n"
        "  boggart build <issue>      work a GitHub issue to a PR with green CI\n"
        "                             (boggart build --help)\n"
        "  boggart keys list          every bound key, studio and bmux cTUI (--json)\n"
        "  boggart doctor             check the install and say what is wrong\n"
        "  boggart init               copy the built-in Lua into the data dir to edit\n"
        "  boggart --reset [file]     drop overlay Lua (all, or one module)\n\n"
        "Each command has its own --help. Boggart starts three more for itself:\n"
        "boggart jail, boggart exec-limits and boggart extension-host.\n\n"
        "Every mode runs the one swarm runtime; they differ only in the front end.\n"
        "While a turn's fleet runs: Ctrl-C cancels, p pauses/resumes, k kills the newest.\n\n"
        "options:\n"
        "  -p, --prompt <text>        one-shot prompt\n"
        "      --output-format <f>    -p/--headless output: text (default) | json (one\n"
        "                             result object) | stream-json (NDJSON events);\n"
        "                             stdout carries only that, the rest goes to stderr\n"
        "      --deadline <s>         wall clock for a json/stream-json run, in seconds\n"
        "                             (default 3600; 0 = none; BOGGART_DEADLINE)\n"
        "      --model <id>           model for this run\n"
        "      --role <name>          run as a role bundle (boggart role list)\n"
        "      --effort <level>       reasoning effort: minimal|low|medium|high|xhigh|max\n"
        "      --context-window <n>   context window in tokens (compaction, reply room)\n"
        "      --max-output <n>       longest reply in tokens (default: the model's, else 16000)\n"
        "      --max-rounds <n>       tool rounds one turn may take (default 80)\n"
        "      --memory <tier>        compaction memory: summary (default) | local (graph in the\n"
        "                             local store) | <name> (a graph backend an extension installs)\n"
        "      --perm <mode>          permission mode: auto | edits | smart | manual | chat;\n"
        "                             any other name stops the run (exit 2)\n"
        "      --sandbox <mode>       OS jail for bash and sys.exec: off | workspace-write |\n"
        "                             read-only (default: workspace-write for serve, build, -p,\n"
        "                             --headless and an extension's mode where the OS has a\n"
        "                             jail, else off)\n"
        "      --sandbox-network <p>  jailed commands' network: loopback (default) | deny | allow\n"
        "      --resume [id]          resume a saved session (bare: the newest); with -p or\n"
        "                             --headless the prompt continues it (unknown id: exit 2)\n"
        "                             swarm: go on with one that was cut off\n"
        "      --eval <file.lua>      run a Lua file in the harness\n"
        "      --tui                  full-screen UI (the cTUI: transcript + agents pane)\n"
        "      --no-color             no colour (as NO_COLOR=1)\n"
        "      --plain                no colour, spinner, status row or full-screen UI,\n"
        "                             even on a terminal (as BOGGART_PLAIN=1)\n"
        "      --safe                 start with no overlay Lua and no extensions (also\n"
        "                             BOGGART_SAFE=1); doctor says when it is on\n"
        "      --background           run at background OS priority (also\n"
        "                             BOGGART_LOW_PRIORITY=1); /perf says which\n"
        "      --port <n>             serve: port to listen on (0 = pick one)\n"
        "      --host <addr>          serve: bind address (loopback unless a token is set)\n"
        "      --token <secret>       serve: require this bearer token\n"
        "      --socket <path>        serve: private Unix-domain socket\n"
        "      --bmux-session <name>  serve: saved Bmux session (default: socket path)\n"
        "  -V, --version              print the version\n"
        "  -h, --help                 print this; after a command, the command's own help\n\n"
        "exit codes (-p, --headless):\n"
        "  0 done, 1 the turn failed, 2 bad flags, 3 a tool call was refused (each\n"
        "  refusal is printed to stderr as `refused: <tool> (<why>)`)\n\n"
        "environment:\n"
        " where requests go\n"
        "  ANTHROPIC_BASE_URL         endpoint, e.g. a local server; every model id,\n"
        "                             catalogued or not, goes here when it is set\n"
        "  ANTHROPIC_WIRE             protocol it speaks: anthropic|openai|responses\n"
        "  ANTHROPIC_API_KEY          API key; overrides the stored credential\n"
        "  <PROVIDER>_API_KEY         a catalog provider's key, e.g. DEEPSEEK_API_KEY\n"
        " the run (a flag wins over its variable)\n"
        "  BOGGART_EFFORT             as --effort\n"
        "  BOGGART_CONTEXT_WINDOW     as --context-window\n"
        "  BOGGART_MAX_OUTPUT         as --max-output\n"
        "  BOGGART_MAX_ROUNDS         as --max-rounds\n"
        "  BOGGART_MEMORY             as --memory\n"
        "  BOGGART_GRAPH_AUTOEXPAND   0 stops graph memory expanding records on its own\n"
        "  BOGGART_IDLE_TIMEOUT       seconds a model stream may be silent (default 600)\n"
        "  BOGGART_REQUEST_TIMEOUT    total seconds for a model request (default 0: none)\n"
        "  BOGGART_CONNECT_TIMEOUT    seconds to connect to the endpoint (default 30)\n"
        "  BOGGART_TOOLS              tool profile to offer (full: every tool);\n"
        "                             an unknown name is refused (exit 2)\n"
        "  BOGGART_HEADLESS_POLICY    gated tools with nobody to ask (--headless,\n"
        "                             -p, serve): allow | queue | inbox (serve parks\n"
        "                             them in GET /approvals; elsewhere exit 3);\n"
        "                             unset refuses them\n"
        "  BOGGART_PERM_MODE          permission mode for runs with nobody at a\n"
         "                             terminal (serve, -p, --headless), as --perm:\n"
         "                             auto | edits | smart | manual | chat (default\n"
         "                             smart; the mode saved by the TUI is not used)\n"
        "  BOGGART_SKILL_TRUST        full: model-written skill code runs unsandboxed\n"
        "  BOGGART_SANDBOX            off | workspace-write | read-only: OS jail for bash\n"
        "                             and sys.exec (as --sandbox; docs/sandbox.md)\n"
        "  BOGGART_SANDBOX_NETWORK    allow | loopback | deny (as --sandbox-network)\n"
        "  BOGGART_SANDBOX_WRITE      extra writable dirs, ':'-separated\n"
        "  BOGGART_SANDBOX_SOCKETS    Unix sockets a command may connect to besides\n"
        "                             its own, ':'-separated, or none\n"
        " the fleet\n"
        "  BOGGART_MAX_AGENTS         fan-out cap (default 16)\n"
        "  BOGGART_AUTO_DISPATCH      1: route matching requests to a specialist\n"
        " output and data\n"
        "  BOGGART_OUTPUT_FORMAT      as --output-format\n"
        "  NO_COLOR                   set: no colour (none when not a terminal)\n"
        "  BOGGART_PLAIN              1: as --plain\n"
        "  BOGGART_BACKGROUND         light | dark: the terminal background, when\n"
        "                             COLORFGBG does not say\n"
        "  BOGGART_TRACE              1 or a pattern: tail the bus to stderr\n"
        "  BOGGART_HOME               data directory (store, credentials, overlay Lua)\n"
        "  BOGGART_IMAGES_MAX_BYTES   image store cap; least recently used go first\n"
        "                             (default 268435456; 0: no cap)\n"
        "  BOGGART_SERVE_PORT/_HOST/_TOKEN   serve defaults\n",
        BOGGART_VERSION);
      fflush(stdout);
}

/* boggart.core_help(): the text above, for the Lua help pass (help mode only). */
static int l_core_help(lua_State *L) {
  (void)L;
  print_core_help();
  return 0;
}

/* `boggart serve --help` and `boggart bmux --help` (BMUX-176): each mode's own
 * options, not the whole manual. Static text for the same reason as the core
 * help: it must answer on a machine whose data directory is missing or
 * unwritable, which is when someone is reading it. */
static void print_serve_help(void) {
  printf(
    "usage: boggart serve [--port N] [--host ADDR] [--token SECRET] [--socket PATH]\n"
    "                     [--bmux-session NAME]\n"
    "       boggart serve pair | tokens [list | rm ID]\n\n"
    "Run as a service: the HTTP control plane, webhooks, threads and the Bmux\n"
    "workspace host, until stopped. GET /routes lists every route the listener\n"
    "answers (docs/control-surfaces.md, docs/serve-threads-api.md).\n\n"
    "options:\n"
    "  --port <n>             TCP port (default 0: pick a free one and print it)\n"
    "  --host <addr>          bind address (default 127.0.0.1)\n"
    "  --token <secret>       require this bearer token; without one a TCP\n"
    "                         listener generates its own\n"
    "  --socket <path>        listen on a private Unix-domain socket instead of\n"
    "                         TCP; no token is generated (the file mode guards it)\n"
    "  --bmux-session <name>  the saved Bmux session to restore and journal\n"
    "                         (default: the socket path)\n"
    "  --perm <mode>          permission mode of its turns (default smart):\n"
    "                         auto | edits | smart | manual | chat\n\n"
    "token file:\n"
    "  A generated token is printed and written to $BOGGART_HOME/serve/<port>.token\n"
    "  (0600, deleted on stop) so a local `boggart connect` can find it. A token\n"
    "  given by --token or BOGGART_SERVE_TOKEN is never written to disk.\n\n"
    "subcommands:\n"
    "  pair                   print a one-time pairing link for a new client\n"
    "  tokens [list | rm ID]  scoped, revocable tokens\n\n"
    "environment:\n"
    "  BOGGART_SERVE_PORT, BOGGART_SERVE_HOST, BOGGART_SERVE_TOKEN   as the flags\n"
    "  BOGGART_SERVE_TOKEN_FILE   read the token from this file (16+ characters)\n"
    "  BOGGART_SERVE_TRACE_ROUTES 1: log each request's route\n"
    "  BOGGART_HEADLESS_POLICY    gated tools with nobody to ask: allow | queue | inbox\n");
  fflush(stdout);
}

static void print_bmux_help(void) {
  printf(
    "usage: boggart bmux [bmux://inbox/ID] --socket PATH [--token SECRET]\n"
    "       boggart bmux ls | rename OLD NEW | kill NAME\n\n"
    "Attach the Bmux terminal workspace to a running `boggart serve`. With the\n"
    "link from an inbox notice, it opens on that ask; you still answer it.\n\n"
    "options:\n"
    "  --socket <path>        the serve's Unix-domain socket (boggart serve --socket)\n"
    "  --token <secret>       bearer token, when the serve requires one\n"
    "                         (default: BOGGART_SERVE_TOKEN)\n\n"
    "saved sessions (no server needed):\n"
    "  ls                     every saved session: name, live or saved, size\n"
    "  rename OLD NEW         rename a saved session no live server owns\n"
    "  kill NAME              delete a saved session no live server owns\n");
  fflush(stdout);
}

static void print_swarm_help(void) {
  printf(
    "usage: boggart swarm [\"<task>\"] [options]\n\n"
    "Give the task to a coordinator, which hands parts of it to other agents and\n"
    "puts their results together. With no task it reads one after another from the\n"
    "terminal. With a task the exit code is 1 when an agent failed, else 0.\n\n"
    "options:\n"
    "  --tui                  watch the agents full-screen\n"
    "  --resume               first redeliver messages an earlier run left undelivered\n"
    "  --model, --effort, --context-window, --max-output, --max-rounds, --memory,\n"
    "  --sandbox\n"
    "                         as in boggart --help\n\n"
    "environment:\n"
    "  BOGGART_MAX_AGENTS     how many agents may run (default 16)\n");
  fflush(stdout);
}

static void print_doctor_help(void) {
  printf(
    "usage: boggart doctor [--safe]\n\n"
    "Check the install and say what is wrong: the data directory and its files, the\n"
    "store, the credential and endpoint, MCP servers, overlay Lua and extensions.\n"
    "It repairs nothing. Exit 0 when nothing needs doing, else 1.\n\n"
    "  --safe                 start with no overlay Lua and no extensions, for when\n"
    "                         one of them stops doctor from starting\n");
  fflush(stdout);
}

static void print_init_help(void) {
  printf(
    "usage: boggart init\n\n"
    "Copy the built-in Lua modules into $BOGGART_HOME/lua to edit. A copy changes\n"
    "nothing until it is edited; then it is used instead of the built-in module. A\n"
    "file that is already there is kept.\n\n"
    "  boggart --reset [module]   drop every file there, or one module's\n"
    "  boggart --safe             start without them\n");
  fflush(stdout);
}

static void print_limits_help(void) {
  printf(
    "usage: boggart exec-limits [--cpu=SECONDS] [--as=BYTES] [--nofile=N] [--fsize=BYTES]\n"
    "                           -- program [args...]\n"
    "  Runs the program under these resource limits. Boggart starts it for itself.\n"
    "  A limit this platform does not hold is refused, and nothing is run (exit 125).\n");
  fflush(stdout);
}

static void print_extension_host_help(void) {
  printf(
    "usage: boggart extension-host <library>\n"
    "  Loads one native plugin and answers calls to it on stdin and stdout, so that\n"
    "  a crash in it ends this process only. Boggart starts it for itself\n"
    "  (docs/native-extensions.md).\n");
  fflush(stdout);
}

/* The mode whose own help answers this argv, or NULL. `serve pair` and `serve
 * tokens` are commands of their own and print it from Lua. */
typedef void (*help_fn)(void);
static help_fn mode_help(int argc, char **argv) {
  if (argc < 2) return NULL;
  if (strcmp(argv[1], "bmux") == 0) return print_bmux_help;
  if (strcmp(argv[1], "swarm") == 0) return print_swarm_help;
  if (strcmp(argv[1], "doctor") == 0) return print_doctor_help;
  if (strcmp(argv[1], "init") == 0) return print_init_help;
  if (strcmp(argv[1], "exec-limits") == 0) return print_limits_help;
  if (strcmp(argv[1], "extension-host") == 0) return print_extension_host_help;
  if (strcmp(argv[1], "serve") == 0) {
    if (argc > 2 && (strcmp(argv[2], "pair") == 0 || strcmp(argv[2], "tokens") == 0)) return NULL;
    return print_serve_help;
  }
  return NULL;
}

static int is_help_flag(const char *a) { return strcmp(a, "--help") == 0 || strcmp(a, "-h") == 0; }

/* 0: run normally. 1: answered here, exit 0. 2: help was asked for and the
 * Lua help pass runs next (lua/modes.lua): it adds the commands extensions
 * register, and answers for a command whose usage is in Lua and for an
 * extension's mode. The core text is still printed here first whenever the
 * first word is a flag, so a broken install still gets it; main() prints it
 * afterwards if the Lua pass fails before printing anything. */
static int early_exit_flags(int argc, char **argv) {
  if (bog_version_flag(argc, argv)) return 1; /* src/bogversion.h */
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--") == 0) break;
    if (is_help_flag(argv[i])) {
      help_fn own = mode_help(argc, argv);
      if (own) { own(); return 1; }
      if (argv[1][0] == '-') print_core_help();
      const char *off = getenv("BOGGART_NO_EXTENSIONS");
      if (off && *off && strcmp(off, "0") != 0 && !is_builtin_subcommand(argv[1])) {
        if (!core_help_printed) print_core_help();
        return 1;
      }
      return 2;
    }
  }
  return 0;
}

int main(int argc, char **argv) {
  bpty_reexec(argc,argv);
  /* `boggart --safe serve` is `boggart serve` in safe mode, not the prompt
   * "serve". Only before one of C's own verbs; any other word after it is
   * still read by configure(). */
  int lead = 1;
  while (lead < argc && !strcmp(argv[lead], "--safe")) lead++;
  if (lead > 1 && lead < argc && is_builtin_subcommand(argv[lead])) {
    safe_before_verb = 1;
    argv[lead - 1] = argv[0];
    argv += lead - 1;
    argc -= lead - 1;
  }
  /* `ctl hooks` writes wrapper scripts from the Lua profiles, so it boots
   * Lua like the other scripted verbs; the rest of ctl stays one exec. */
  int ctl_hooks = argc > 2 && !strcmp(argv[1], "ctl") && !strcmp(argv[2], "hooks");
  if(argc>1 && !strcmp(argv[1],"ctl") && !ctl_hooks)return boggart_ctl_main(argc-2,argv+2);
  /* `boggart jail` runs before any Lua state or store exists: it is the
   * sandboxed child of a bash call, and must cost one exec, not a boot. */
  if(argc>1 && !strcmp(argv[1],"jail"))return boggart_jail_main(argc-2,argv+2);
  if(argc==3 && (!strcmp(argv[1],"exec-limits") || !strcmp(argv[1],"extension-host")) && is_help_flag(argv[2])) {
    mode_help(argc, argv)();
    return 0;
  }
  if(argc>1 && !strcmp(argv[1],"exec-limits"))return boggart_limits_main(argc-2,argv+2);
  /* `boggart extension-host` likewise: an isolated native plugin needs a
   * process to crash in, not a Lua boot (docs/native-extensions.md). */
  if(argc>1 && !strcmp(argv[1],"extension-host"))return boggart_extension_host_main(argc-2,argv+2);
  /* `boggart thread --help` is the verb's own help (lua/threadcli.lua). */
  int thread_verb = argc > 1 && (!strcmp(argv[1], "thread") || !strcmp(argv[1], "threads")
                                 || !strcmp(argv[1], "mcp") || !strcmp(argv[1], "connect")
                                 || !strcmp(argv[1], "acp") || !strcmp(argv[1], "service")
                                 || !strcmp(argv[1], "review") || !strcmp(argv[1], "update")
                                 || !strcmp(argv[1], "uninstall") || !strcmp(argv[1], "ssh")
                                 || !strcmp(argv[1], "build") || !strcmp(argv[1], "store")
                                 || (!strcmp(argv[1], "serve") && argc > 2
                                     && (!strcmp(argv[2], "pair") || !strcmp(argv[2], "tokens")))
                                 || (!strcmp(argv[1], "keys") && (argc < 3 || argv[2][0] == '-'
                                                                  || !strcmp(argv[2], "list")))
                                 || ctl_hooks);
  int early = thread_verb ? 0 : early_exit_flags(argc, argv);
  if (early == 1) return 0;
  int help_pass = early == 2;
  if (argc > 1 && !strcmp(argv[1], "acp")) acp_isolate_stdout();
  /* First: a crash anywhere after this point gets a report with the C and Lua
   * stacks in <data dir>/crashes (src/bogcrash.c, BOG-9). */
  bog_crash_install();
#ifndef _WIN32
  /* MCP stdio children can abort. A later write is SIGPIPE; that is a
   * dead tool, not a reason for this process to die. */
  signal(SIGPIPE, SIG_IGN);
  /* the commands a turn is running stop with this process, in the TUI too */
  bog_groups_on_signal();
  tc_before_death = bog_groups_stop;
#endif
  bpty_raise_files();
  /* Counting allocator rather than luaL_newstate: the generated-tool memory
   * limit needs real byte counts, which the GC no longer reports for strings
   * on Lua 5.5. See src/lmem.c. */
  lua_State *L = boggart_newstate();
  if (!L) { fprintf(stderr, "boggart: cannot create Lua state\n"); return 1; }
  bog_crash_set_lua(L);
  luaL_openlibs(L);
  register_boggart(L, argc, argv);
  if (help_pass) {
    lua_getglobal(L, "boggart");
    lua_pushstring(L, "help");          lua_setfield(L, -2, "mode");
    lua_pushcfunction(L, l_core_help);  lua_setfield(L, -2, "core_help");
    lua_pop(L, 1);
  }
  boggart_open_mem(L);

  size_t len = 0;
  const char *boot = boggart_embedded_get("boot", &len);
  if (!boot && help_pass) {
    if (!core_help_printed) print_core_help();
    lua_close(L);
    return 0;
  }
  if (!boot) {
    fprintf(stderr, "boggart: embedded boot module missing\n");
    lua_close(L);
    return 1;
  }

  lua_pushcfunction(L, msghandler);
  int base = lua_gettop(L);
  if (luaL_loadbuffer(L, boot, len, "@boot") != LUA_OK) {
    fprintf(stderr, "boggart: boot load error: %s\n", lua_tostring(L, -1));
    lua_close(L);
    return 1;
  }
  int rc = lua_pcall(L, 0, 1, base);
  int status = 0;
  if (rc != LUA_OK) {
    if (!help_pass) fprintf(stderr, "boggart: %s\n", lua_tostring(L, -1));
    status = 1;
  } else if (lua_isinteger(L, -1)) {
    status = (int)lua_tointeger(L, -1);
  }
  /* --help always answers and always exits 0: whatever the extension pass
   * did, the core text is printed if nothing else was. */
  if (help_pass) {
    if (status != 0 && !core_help_printed) print_core_help();
    status = 0;
  }
  /* Close our raw curl-on-libuv handles before lua_close() runs luv's loop_gc,
   * which would otherwise type-confuse on their non-luv handle->data and fault
   * at exit (the exit-139 crash). See boggart_http_shutdown in src/lhttp.c. */
  boggart_channel_quiesce(L);
  boggart_transport_shutdown(L);
  boggart_serve_shutdown(L);
  boggart_http_shutdown(L);
  boggart_station_shutdown(L);
  boggart_zmq_shutdown(L);
  boggart_terminal_shutdown(L);
  boggart_channel_shutdown(L);
  /* Free the warm whisper context before GGML's Metal device destructors run at
   * exit, which assert every residency set was released. See src/lvoice.c. */
  boggart_voice_shutdown();
  lua_close(L);
  return status;
}

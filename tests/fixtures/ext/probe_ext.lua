-- tests/fixtures/ext/probe_ext.lua -- counts how often it is loaded and
-- initialised (tests/ext_boot.lua). Globals are rawset: boot has not enabled
-- strict yet when extensions load, but a test must not depend on that.
rawset(_G, "EXT_PROBE_LOADS", (rawget(_G, "EXT_PROBE_LOADS") or 0) + 1)
return function(bog)
  rawset(_G, "EXT_PROBE_INITS", (rawget(_G, "EXT_PROBE_INITS") or 0) + 1)
  -- what the mode was when init ran: still the C mode, before dispatch
  rawset(_G, "EXT_PROBE_MODE", bog.mode)
  rawset(_G, "EXT_PROBE_HAS_TOOLS", bog.tools ~= nil)
end

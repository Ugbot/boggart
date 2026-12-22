-- openapi.lua -- print the OpenAPI document of `boggart serve` (BTEAM-83).
--
--   boggart --eval tools/openapi.lua > docs/openapi.json
--
-- Built from the live route table (lua/openapi.lua), so regenerating after a
-- route change is the whole upkeep; tests/openapi_spec.lua fails until then.
local api = require("openapi")
io.write(api.render(api.spec(require("control").routes)))

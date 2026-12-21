-- tests/fixtures/ext/bad_ext.lua -- an extension whose init raises
-- (tests/ext_boot.lua): boot must record it and carry on.
return { init = function() error("bad_ext exploded on purpose") end }

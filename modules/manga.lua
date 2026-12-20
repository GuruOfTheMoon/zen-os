-- Entry point shim: KOReader's plugin loader only adds "?.lua" package paths,
-- not "?/init.lua", so modules/manga/init.lua needs this module file.
return require("modules/manga/init")

-- Pure reader settings schema and merging. Global defaults live in
-- config.manga.reader; per-series overrides live in the manga database.
local M = {}

M.DEFAULTS = {
    mode = "paged",
    direction = "rtl",
    fit = "width",
    auto_advance = false,
}

local function normalize_value(key, value)
    if key == "mode" and (value == "paged" or value == "strip") then
        return value
    elseif key == "direction" and (value == "rtl" or value == "ltr") then
        return value
    elseif key == "fit" and (value == "width" or value == "page") then
        return value
    elseif key == "auto_advance" then
        if value == true or value == 1 or value == "1" or value == "true" then
            return true
        elseif value == false or value == 0 or value == "0" or value == "false" then
            return false
        end
    end
    return nil
end

-- Merges valid fields from defaults and override over M.DEFAULTS. Invalid or
-- missing fields fall back to the next layer.
function M.merge(defaults, override)
    local out = {}
    for key, fallback in pairs(M.DEFAULTS) do
        local value = normalize_value(key, type(defaults) == "table" and defaults[key] or nil)
        if value == nil then value = fallback end
        local overridden = normalize_value(key, type(override) == "table" and override[key] or nil)
        if overridden ~= nil then value = overridden end
        out[key] = value
    end
    return out
end

function M.from_config(config)
    local reader
    if type(config) == "table" and type(config.manga) == "table" then
        reader = config.manga.reader
    end
    return M.merge(M.DEFAULTS, reader)
end

return M

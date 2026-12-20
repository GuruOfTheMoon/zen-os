local _ = require("gettext")

local M = {}

local function matches_language(source, language)
    local lang = type(source.lang) == "string" and source.lang or ""
    if type(language) ~= "string" or language == "" or language == "all" then
        return true
    end
    return lang == language or lang == "all"
end

function M.filter(sources, server)
    server = type(server) == "table" and server or {}
    local out = {}
    for _i, source in ipairs(sources or {}) do
        if (server.show_nsfw == true or source.is_nsfw ~= true)
                and matches_language(source, server.language) then
            out[#out + 1] = source
        end
    end
    return out
end

function M.order(sources, last_used_id)
    local out, first = {}, nil
    for _i, source in ipairs(sources or {}) do
        if last_used_id ~= nil and tostring(source.id) == tostring(last_used_id) then
            first = source
        else
            out[#out + 1] = source
        end
    end
    if first then table.insert(out, 1, first) end
    return out
end

function M.label(source)
    local label = source.display_name
    if type(label) ~= "string" or label == "" then label = source.name end
    return type(label) == "string" and label ~= "" and label or tostring(source.id or "?")
end

function M.detail(source)
    local parts = {}
    if type(source.lang) == "string" and source.lang ~= "" then
        parts[#parts + 1] = source.lang == "localsourcelang" and _("Local") or source.lang:upper()
    end
    if source.is_nsfw then parts[#parts + 1] = _("NSFW") end
    return table.concat(parts, " · ")
end

return M

local _ = require("gettext")

local M = {}

function M.message(err)
    local kind = type(err) == "table" and err.kind or nil
    if kind == "offline" then
        return _("Offline — could not reach the manga server.")
    elseif kind == "unauthorized" then
        return _("Authentication failed — check the username and password in Manga settings.")
    elseif kind == "forbidden" then
        return _("The manga server refused the request.")
    elseif kind == "rate_limited" then
        return _("The manga server is rate limiting requests — try again later.")
    elseif kind == "server" then
        return _("The manga server reported an error.")
    elseif kind == "graphql" then
        local message = type(err) == "table" and err.message or nil
        if type(message) == "string" and message:lower():find("cloudflare bypass", 1, true) then
            return _("This source needs Cloudflare bypass on the Suwayomi server (enable FlareSolverr).")
        end
        if type(message) == "string" and message:lower():find("collection is empty", 1, true) then
            return _("This series is no longer available on the manga server.")
        end
        return type(message) == "string" and message ~= ""
            and message or _("The manga server rejected the request.")
    elseif kind == "invalid_url" then
        return _("The manga server URL is invalid — check Manga settings.")
    elseif kind == "not_found" then
        return _("The manga server endpoint was not found — check the server URL.")
    elseif kind == "no_pages" then
        return _("No pages found for this chapter.")
    elseif kind == "too_large" then
        return _("This page image is too large to display.")
    elseif kind == "malformed" then
        return _("The manga server returned an unexpected response.")
    elseif kind == "unsupported" then
        return _("This image format is not supported by KOReader.")
    elseif kind == "storage" then
        return _("Could not save the download to the library folder.")
    end
    return _("Could not reach the manga server.")
end

return M

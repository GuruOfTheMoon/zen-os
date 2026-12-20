-- modules/manga/ui/paging.lua
-- Grid paging helper for the browse grid. A grid page can cross an API-page
-- boundary (e.g. 12 items per grid page, 50 per API page); render only shows
-- items that are already loaded, so the page must be filled before advancing
-- or the unfetched tail would be skipped.

local M = {}

-- Calls fetch() while fewer than `needed` items are loaded and more pages are
-- available. `count` returns the current item count, `has_next` whether the
-- source has more pages, and `fetch` returns ok, err. Stops after max_fetches
-- attempts so duplicate-only API pages cannot loop forever.
function M.fill(needed, count, has_next, fetch, max_fetches)
    local limit = tonumber(max_fetches) or 8
    local attempts = 0
    while count() < needed and has_next() and attempts < limit do
        local ok, err = fetch()
        if not ok then return false, err end
        attempts = attempts + 1
    end
    return true, nil, attempts
end

return M


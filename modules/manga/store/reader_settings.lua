-- Per-series reader settings overrides, keyed by source and manga ids.
-- A missing row means "use the global defaults from config.manga.reader".
local ReaderOptions = require("modules/manga/reader_options")
local db = require("modules/manga/store/db")

local M = {}

local function as_id(value)
    if type(value) == "string" then
        if value == "" then return nil end
        return value
    end
    if type(value) == "number" then return tostring(value) end
    return nil
end

local function row_to_settings(row)
    return {
        mode = row.mode,
        direction = row.direction,
        fit = row.fit,
        auto_advance = row.auto_advance == 1,
        updated_at = row.updated_at,
    }
end

-- Returns the stored override row, or nil when this series only uses defaults.
function M.get(source_id, manga_id)
    local sid, mid = as_id(source_id), as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, [[
SELECT mode, direction, fit, auto_advance, updated_at
FROM manga_reader_settings
WHERE source_id = ? AND manga_id = ? LIMIT 1
]], sid, mid)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_settings(rows[1])
end

-- Resolves global defaults with the series' stored overrides.
-- Returns settings, is_custom, err. A database error falls back to defaults.
function M.resolve(source_id, manga_id, defaults)
    local override, err = M.get(source_id, manga_id)
    if err then
        return ReaderOptions.merge(defaults), false, err
    end
    return ReaderOptions.merge(defaults, override), override ~= nil, nil
end

-- Saves the fully resolved settings for one series, pinning all fields to it.
function M.save(source_id, manga_id, settings)
    local sid, mid = as_id(source_id), as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local normalized = ReaderOptions.merge(ReaderOptions.DEFAULTS, settings)
    local ok, err = db.withDB(function(conn)
        return db.run(conn, [[
INSERT INTO manga_reader_settings
    (source_id, manga_id, mode, direction, fit, auto_advance, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(source_id, manga_id) DO UPDATE SET
    mode = excluded.mode,
    direction = excluded.direction,
    fit = excluded.fit,
    auto_advance = excluded.auto_advance,
    updated_at = excluded.updated_at
]], sid, mid, normalized.mode, normalized.direction, normalized.fit,
            normalized.auto_advance and 1 or 0, os.time())
    end)
    if not ok then return nil, err end
    return true
end

-- Removes a series' override so it inherits the global defaults again.
function M.clear(source_id, manga_id)
    local sid, mid = as_id(source_id), as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local ok, err = db.withDB(function(conn)
        return db.run(conn,
            "DELETE FROM manga_reader_settings WHERE source_id = ? AND manga_id = ?",
            sid, mid)
    end)
    if not ok then return nil, err end
    return true
end

return M

-- modules/manga/store/sources.lua
-- Cached source list, last-used source and saved per-source state (filters/sort).

local db = require("modules/manga/store/db")
local logger = require("common/zen_logger").new("manga_sources")

local M = {}

local COLUMNS = [[
    source_id, name, lang, display_name, icon_url,
    supports_latest, is_configurable, is_nsfw,
    last_used_at, filters_json, sort
]]

local UPSERT_SQL = [[
INSERT INTO manga_sources (
    source_id, name, lang, display_name, icon_url,
    supports_latest, is_configurable, is_nsfw,
    last_used_at, filters_json, sort
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(source_id) DO UPDATE SET
    name = excluded.name,
    lang = excluded.lang,
    display_name = excluded.display_name,
    icon_url = excluded.icon_url,
    supports_latest = excluded.supports_latest,
    is_configurable = excluded.is_configurable,
    is_nsfw = excluded.is_nsfw
]]

local function as_id(value)
    if type(value) == "string" then
        if value == "" then return nil end
        return value
    end
    if type(value) == "number" then return tostring(value) end
    return nil
end

local function as_string(value)
    if type(value) == "string" then return value end
    if type(value) == "number" then return tostring(value) end
    return nil
end

local function as_flag(value)
    if value == true or value == 1 then return 1 end
    if value == false or value == 0 then return 0 end
    if type(value) == "string" then
        local lowered = value:lower()
        if lowered == "true" or lowered == "1" then return 1 end
        if lowered == "false" or lowered == "0" then return 0 end
    end
    return nil
end

local function as_time(value)
    if type(value) == "number" then return math.floor(value) end
    if type(value) == "string" then
        local number = tonumber(value)
        if number then return math.floor(number) end
    end
    return nil
end

local function pick(raw, snake, camel)
    local value = raw[snake]
    if value == nil then value = raw[camel] end
    return value
end

local function row_to_source(row)
    return {
        id = tostring(row.source_id),
        name = row.name,
        lang = row.lang,
        display_name = row.display_name or row.name,
        icon_url = row.icon_url,
        supports_latest = row.supports_latest == 1,
        is_configurable = row.is_configurable == 1,
        is_nsfw = row.is_nsfw == 1,
        last_used_at = as_time(row.last_used_at),
        filters_json = row.filters_json,
        sort = row.sort,
    }
end

-- Accepts the normalized API model (snake_case) as well as raw camelCase
-- GraphQL source objects, returning a row ready to store.
local function normalize_source(raw, index)
    if type(raw) ~= "table" then
        return nil, "invalid source at index " .. tostring(index) .. ": expected a table"
    end
    local id = as_id(raw.id) or as_id(raw.source_id) or as_id(raw.sourceId)
    if not id then
        return nil, "invalid source at index " .. tostring(index) .. ": missing id"
    end
    local name = as_string(raw.name)
    local display_name = as_string(pick(raw, "display_name", "displayName"))
    if not name then name = display_name end
    if not name then name = id end
    if not display_name then display_name = name end
    return {
        id = id,
        name = name,
        lang = as_string(raw.lang),
        display_name = display_name,
        icon_url = as_string(pick(raw, "icon_url", "iconUrl")),
        supports_latest = as_flag(pick(raw, "supports_latest", "supportsLatest")) or 0,
        is_configurable = as_flag(pick(raw, "is_configurable", "isConfigurable")) or 0,
        is_nsfw = as_flag(pick(raw, "is_nsfw", "isNsfw")) or 0,
        last_used_at = as_time(pick(raw, "last_used_at", "lastUsedAt")),
        filters_json = as_string(pick(raw, "filters_json", "filtersJson")),
        sort = as_string(raw.sort),
    }
end

-- Returns the cached sources, most recently used first, then alphabetically.
function M.list()
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_sources
ORDER BY last_used_at DESC, name COLLATE NOCASE ASC, source_id ASC
]])
    end)
    if not rows then return nil, err end
    local sources = {}
    for _i, row in ipairs(rows) do
        sources[#sources + 1] = row_to_source(row)
    end
    return sources
end

-- Returns a single cached source, or nil when it is not cached.
function M.get(id)
    local source_id = as_id(id)
    if not source_id then return nil, "invalid source id" end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_sources WHERE source_id = ? LIMIT 1
]], source_id)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_source(rows[1])
end

-- Replaces the cached source list with the server response: upserts every
-- current source, preserves last_used_at/filters_json/sort for ids that
-- remain, and removes ids that are gone.
function M.replaceAll(sources)
    if type(sources) ~= "table" then
        return nil, "sources must be a table"
    end
    local normalized, seen = {}, {}
    for index, raw in ipairs(sources) do
        local source, source_err = normalize_source(raw, index)
        if not source then
            logger.warn("refusing malformed source list:", source_err)
            return nil, source_err
        end
        normalized[#normalized + 1] = source
        seen[source.id] = true
    end
    local ok, err = db.transaction(function(conn)
        local existing, query_err = db.query(conn, "SELECT source_id FROM manga_sources")
        if not existing then return nil, query_err end
        for _i, source in ipairs(normalized) do
            local upserted, upsert_err = db.run(conn, UPSERT_SQL,
                source.id, source.name, source.lang, source.display_name, source.icon_url,
                source.supports_latest, source.is_configurable, source.is_nsfw,
                source.last_used_at, source.filters_json, source.sort)
            if not upserted then return nil, upsert_err end
        end
        for _i, row in ipairs(existing) do
            local id = tostring(row.source_id)
            if not seen[id] then
                local removed, remove_err = db.run(conn,
                    "DELETE FROM manga_sources WHERE source_id = ?", id)
                if not removed then return nil, remove_err end
            end
        end
        return true
    end)
    if not ok then
        logger.warn("could not replace source cache:", err)
        return nil, err
    end
    return true
end

-- Marks a source as the most recently used one.
function M.touch(id)
    local source_id = as_id(id)
    if not source_id then return nil, "invalid source id" end
    local now = os.time()
    local ok, err = db.withDB(function(conn)
        local existing, query_err = db.query(conn,
            "SELECT source_id FROM manga_sources WHERE source_id = ? LIMIT 1", source_id)
        if not existing then return nil, query_err end
        if #existing == 0 then return nil, "source not found" end
        return db.run(conn,
            "UPDATE manga_sources SET last_used_at = ? WHERE source_id = ?",
            now, source_id)
    end)
    if not ok then return nil, err end
    return true
end

-- Saves a source's browse state (serialized filters and sort) so the next
-- visit restores it. Empty strings clear the stored state.
function M.save_preferences(id, filters_json, sort)
    local source_id = as_id(id)
    if not source_id then return nil, "invalid source id" end
    filters_json = filters_json or ""
    sort = sort or ""
    if type(filters_json) ~= "string" or type(sort) ~= "string" then
        return nil, "preferences must be strings"
    end
    local ok, err = db.withDB(function(conn)
        local existing, query_err = db.query(conn,
            "SELECT source_id FROM manga_sources WHERE source_id = ? LIMIT 1", source_id)
        if not existing then return nil, query_err end
        if #existing == 0 then return nil, "source not found" end
        return db.run(conn,
            "UPDATE manga_sources SET filters_json = ?, sort = ? WHERE source_id = ?",
            filters_json, sort, source_id)
    end)
    if not ok then return nil, err end
    return true
end

-- Returns the most recently touched source, or nil when none was ever used.
function M.last_used()
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_sources
WHERE last_used_at IS NOT NULL
ORDER BY last_used_at DESC, name COLLATE NOCASE ASC, source_id ASC
LIMIT 1
]])
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_source(rows[1])
end

-- Drops the cached source list (the server list is fetched again on refresh).
function M.clear()
    local ok, err = db.withDB(function(conn)
        return db.run(conn, "DELETE FROM manga_sources")
    end)
    if not ok then return nil, err end
    return true
end

return M

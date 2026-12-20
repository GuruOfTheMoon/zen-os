-- modules/manga/store/downloads.lua
-- Download queue and finished CBZ rows (manga_downloads).

local db = require("modules/manga/store/db")

local M = {}

local COLUMNS = [[
    chapter_id, library_id, source_id, manga_id, series_title, chapter_title,
    chapter_number, scanlator, author, language, state, percent, path, bytes,
    error, page_count, created_at, updated_at, finished_at
]]

local STATES = {
    queued = true,
    downloading = true,
    done = true,
    error = true,
}

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function as_id(value)
    if type(value) == "string" then
        if value == "" then return nil end
        return value
    end
    if type(value) == "number" then return tostring(value) end
    return nil
end

local function as_text(value)
    if type(value) == "string" then return value end
    if type(value) == "number" then return tostring(value) end
    return ""
end

local function as_library_id(value)
    local number = tonumber(value)
    if not number or number <= 0 or number ~= math.floor(number) then return nil end
    return math.floor(number)
end

local function as_number(value)
    local number = tonumber(value)
    if number == nil or number ~= number then return nil end
    return number
end

local function as_int(value)
    local number = tonumber(value)
    if number == nil or number ~= number then return nil end
    return math.floor(number)
end

local function as_time(value)
    local number = tonumber(value)
    if number == nil or number ~= number then return os.time() end
    return math.floor(number)
end

local function as_percent(value)
    local number = as_number(value) or 0
    number = math.floor(number + 0.5)
    if number < 0 then return 0 end
    if number > 100 then return 100 end
    return number
end

local function row_to_download(row)
    local state = row.state
    if not STATES[state] then state = "queued" end
    return {
        chapter_id = row.chapter_id,
        library_id = row.library_id,
        source_id = row.source_id,
        manga_id = row.manga_id,
        series_title = row.series_title or "",
        chapter_title = row.chapter_title or "",
        chapter_number = as_number(row.chapter_number),
        scanlator = row.scanlator or "",
        author = row.author or "",
        language = row.language or "",
        state = state,
        percent = as_percent(row.percent),
        path = row.path,
        bytes = as_int(row.bytes),
        error = row.error,
        page_count = as_int(row.page_count),
        created_at = as_int(row.created_at),
        updated_at = as_int(row.updated_at),
        finished_at = as_int(row.finished_at),
    }
end

local function normalize_meta(meta)
    if type(meta) ~= "table" then return nil, "metadata must be a table" end
    local chapter_id = as_id(meta.chapter_id)
    if not chapter_id then return nil, "chapter_id is required" end
    return {
        chapter_id = chapter_id,
        library_id = as_library_id(meta.library_id),
        source_id = as_text(meta.source_id),
        manga_id = as_text(meta.manga_id),
        series_title = trim(as_text(meta.series_title)),
        chapter_title = trim(as_text(meta.chapter_title)),
        chapter_number = as_number(meta.chapter_number),
        scanlator = trim(as_text(meta.scanlator)),
        author = trim(as_text(meta.author)),
        language = trim(as_text(meta.language)),
    }
end

-- Adds a chapter to the queue. An existing done or active row is returned
-- unchanged (second result false); an error row is reset for another attempt.
function M.queue(meta, now)
    local fields, meta_err = normalize_meta(meta)
    if not fields then return nil, meta_err end
    local stamp = as_time(now)
    return db.withDB(function(conn)
        local existing, query_err = db.query(conn,
            "SELECT " .. COLUMNS .. " FROM manga_downloads WHERE chapter_id = ? LIMIT 1",
            fields.chapter_id)
        if not existing then return nil, query_err end
        if #existing > 0 then
            local row = row_to_download(existing[1])
            local same_series = (fields.source_id == "" or row.source_id == ""
                    or fields.source_id == row.source_id)
                and (fields.manga_id == "" or row.manga_id == ""
                    or fields.manga_id == row.manga_id)
            if same_series and (row.state == "done" or row.state == "queued"
                    or row.state == "downloading") then
                return row, false
            end
        end
        local ok, run_err = db.run(conn, [[
INSERT INTO manga_downloads (
    chapter_id, library_id, source_id, manga_id, series_title, chapter_title,
    chapter_number, scanlator, author, language, state, percent, path, bytes,
    error, page_count, created_at, updated_at, finished_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', 0, NULL, NULL, NULL, NULL, ?, ?, NULL)
ON CONFLICT(chapter_id) DO UPDATE SET
    library_id = excluded.library_id,
    source_id = excluded.source_id,
    manga_id = excluded.manga_id,
    series_title = excluded.series_title,
    chapter_title = excluded.chapter_title,
    chapter_number = excluded.chapter_number,
    scanlator = excluded.scanlator,
    author = excluded.author,
    language = excluded.language,
    state = 'queued',
    percent = 0,
    path = NULL,
    bytes = NULL,
    error = NULL,
    page_count = NULL,
    created_at = excluded.created_at,
    updated_at = excluded.updated_at,
    finished_at = NULL
]],
            fields.chapter_id, fields.library_id, fields.source_id, fields.manga_id,
            fields.series_title, fields.chapter_title, fields.chapter_number,
            fields.scanlator, fields.author, fields.language, stamp, stamp)
        if not ok then return nil, run_err end
        local rows, select_err = db.query(conn,
            "SELECT " .. COLUMNS .. " FROM manga_downloads WHERE chapter_id = ? LIMIT 1",
            fields.chapter_id)
        if not rows then return nil, select_err end
        if #rows == 0 then return nil, "download row was not stored" end
        return row_to_download(rows[1]), true
    end)
end

function M.get(chapter_id)
    local id = as_id(chapter_id)
    if not id then return nil, "invalid chapter id" end
    local rows, err = db.withDB(function(conn)
        return db.query(conn,
            "SELECT " .. COLUMNS .. " FROM manga_downloads WHERE chapter_id = ? LIMIT 1", id)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_download(rows[1])
end

-- Returns every row: active jobs first (oldest queued first), then errors and
-- finished downloads (newest first).
function M.list()
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_downloads
ORDER BY CASE state
        WHEN 'downloading' THEN 0
        WHEN 'queued' THEN 1
        WHEN 'error' THEN 2
        WHEN 'done' THEN 3
        ELSE 4
    END,
    CASE WHEN state IN ('downloading', 'queued') THEN created_at END ASC,
    updated_at DESC, rowid DESC
]])
    end)
    if not rows then return nil, err end
    local list = {}
    for _i, row in ipairs(rows) do
        list[#list + 1] = row_to_download(row)
    end
    return list
end

-- Returns all rows keyed by chapter id, for overlaying state on chapter lists.
function M.map()
    local rows, err = M.list()
    if not rows then return nil, err end
    local map = {}
    for _i, row in ipairs(rows) do
        map[tostring(row.chapter_id)] = row
    end
    return map
end

function M.mark_downloading(chapter_id, now)
    local id = as_id(chapter_id)
    if not id then return nil, "invalid chapter id" end
    local ok, err = db.withDB(function(conn)
        return db.run(conn, [[
UPDATE manga_downloads
SET state = 'downloading', percent = 0, error = NULL, updated_at = ?
WHERE chapter_id = ?
]], as_time(now), id)
    end)
    if not ok then return nil, err end
    return true
end

function M.set_progress(chapter_id, percent, page_count, now)
    local id = as_id(chapter_id)
    if not id then return nil, "invalid chapter id" end
    local pages
    if page_count ~= nil then
        pages = as_int(page_count)
        if not pages or pages < 0 then return nil, "invalid page count" end
    end
    local ok, err = db.withDB(function(conn)
        return db.run(conn, [[
UPDATE manga_downloads
SET percent = ?, page_count = COALESCE(?, page_count), updated_at = ?
WHERE chapter_id = ? AND state IN ('queued', 'downloading')
]], as_percent(percent), pages, as_time(now), id)
    end)
    if not ok then return nil, err end
    return true
end

function M.set_done(chapter_id, path, bytes, page_count, now)
    local id = as_id(chapter_id)
    if not id then return nil, "invalid chapter id" end
    if type(path) ~= "string" or path == "" then return nil, "invalid download path" end
    local size = as_int(bytes)
    if not size or size < 0 then size = 0 end
    local pages = as_int(page_count)
    if pages and pages < 0 then pages = nil end
    local stamp = as_time(now)
    local ok, err = db.withDB(function(conn)
        return db.run(conn, [[
UPDATE manga_downloads
SET state = 'done', percent = 100, path = ?, bytes = ?, error = NULL,
    page_count = COALESCE(?, page_count), finished_at = ?, updated_at = ?
WHERE chapter_id = ?
]], path, size, pages, stamp, stamp, id)
    end)
    if not ok then return nil, err end
    return true
end

function M.set_error(chapter_id, message, now)
    local id = as_id(chapter_id)
    if not id then return nil, "invalid chapter id" end
    local text = trim(as_text(message))
    if text == "" then text = "Download failed" end
    local ok, err = db.withDB(function(conn)
        return db.run(conn, [[
UPDATE manga_downloads
SET state = 'error', error = ?, finished_at = NULL, updated_at = ?
WHERE chapter_id = ?
]], text, as_time(now), id)
    end)
    if not ok then return nil, err end
    return true
end

function M.remove(chapter_id)
    local id = as_id(chapter_id)
    if not id then return nil, "invalid chapter id" end
    local ok, err = db.withDB(function(conn)
        return db.run(conn, "DELETE FROM manga_downloads WHERE chapter_id = ?", id)
    end)
    if not ok then return nil, err end
    return true
end

return M

-- modules/manga/store/progress.lua
-- Per-chapter reading progress and the read-state push queue.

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

local function as_library_id(value)
    local number = tonumber(value)
    if not number or number <= 0 or number ~= math.floor(number) then return nil end
    return math.floor(number)
end

local function as_int(value)
    if value == nil then return nil end
    local number = tonumber(value)
    if not number or number ~= number then return nil end
    return math.floor(number)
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

local function row_to_progress(row)
    return {
        library_id = row.library_id,
        chapter_id = row.chapter_id,
        page = row.page or 0,
        page_count = row.page_count,
        completed = row.completed == 1,
        read_at = row.read_at,
    }
end

-- Returns the saved progress for one chapter, or nil when none exists.
function M.get(library_id, chapter_id)
    local lid = as_library_id(library_id)
    if not lid then return nil, "invalid library id" end
    local cid = as_id(chapter_id)
    if not cid then return nil, "invalid chapter id" end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, [[
SELECT library_id, chapter_id, page, page_count, completed, read_at
FROM manga_progress
WHERE library_id = ? AND chapter_id = ? LIMIT 1
]], lid, cid)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_progress(rows[1])
end

-- Upserts the reading progress for one chapter. Returns true or nil, err.
function M.set(library_id, chapter_id, page, page_count, completed)
    local lid = as_library_id(library_id)
    if not lid then return nil, "invalid library id" end
    local cid = as_id(chapter_id)
    if not cid then return nil, "invalid chapter id" end
    local page_value
    if page == nil then
        page_value = 0
    else
        page_value = as_int(page)
        if not page_value then return nil, "invalid page" end
        if page_value < 0 then page_value = 0 end
    end
    local page_count_value = as_int(page_count)
    if page_count_value and page_count_value < 0 then page_count_value = nil end
    local read_at = os.time()
    local ok, err = db.withDB(function(conn)
        return db.run(conn, [[
INSERT INTO manga_progress (library_id, chapter_id, page, page_count, completed, read_at)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(library_id, chapter_id) DO UPDATE SET
    page = excluded.page,
    page_count = excluded.page_count,
    completed = excluded.completed,
    read_at = excluded.read_at
]], lid, cid, page_value, page_count_value, as_flag(completed) or 0, read_at)
    end)
    if not ok then return nil, err end
    return true
end

-- Queues a read-state change to push to the server later. Re-enqueueing the
-- same chapter updates its state and queue time (so "most recently read"
-- ordering sees the latest progress).
-- queued_at is optional and only exists for deterministic tests/migrations.
function M.enqueue_push(chapter_id, is_read, page, queued_at)
    local cid = as_id(chapter_id)
    if not cid then return nil, "invalid chapter id" end
    local page_value
    if page == nil then
        page_value = 0
    else
        page_value = as_int(page)
        if not page_value then return nil, "invalid page" end
        if page_value < 0 then page_value = 0 end
    end
    local read_flag = as_flag(is_read)
    if read_flag == nil and is_read ~= nil then return nil, "invalid is_read" end
    local queued
    if queued_at == nil then
        queued = os.time()
    else
        queued = as_int(queued_at)
        if not queued then return nil, "invalid queued_at" end
    end
    local ok, err = db.withDB(function(conn)
        return db.run(conn, [[
INSERT INTO manga_pending_push (chapter_id, is_read, page, queued_at)
VALUES (?, ?, ?, ?)
ON CONFLICT(chapter_id) DO UPDATE SET
    is_read = excluded.is_read,
    page = excluded.page,
    queued_at = excluded.queued_at
]], cid, read_flag or 0, page_value, queued)
    end)
    if not ok then return nil, err end
    return true
end

-- Returns queued pushes, oldest first.
function M.pending_pushes()
    local rows, err = db.withDB(function(conn)
        return db.query(conn, [[
SELECT chapter_id, is_read, page, queued_at
FROM manga_pending_push
ORDER BY queued_at ASC, rowid ASC
]])
    end)
    if not rows then return nil, err end
    local pushes = {}
    for _i, row in ipairs(rows) do
        pushes[#pushes + 1] = {
            chapter_id = row.chapter_id,
            is_read = row.is_read == 1,
            page = row.page or 0,
            queued_at = row.queued_at,
        }
    end
    return pushes
end

-- Removes one chapter from the push queue.
function M.clear_push(chapter_id)
    local cid = as_id(chapter_id)
    if not cid then return nil, "invalid chapter id" end
    local ok, err = db.withDB(function(conn)
        return db.run(conn, "DELETE FROM manga_pending_push WHERE chapter_id = ?", cid)
    end)
    if not ok then return nil, err end
    return true
end

return M

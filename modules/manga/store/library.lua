-- modules/manga/store/library.lua
-- Local manga library rows (manga_library): favorites (favorite = 1) and
-- series that were opened/read online (favorite = 0, last_read_at set).
-- Favorites and the regular ZenOS Library/Continue views both read from here.

local json = require("json")
local db = require("modules/manga/store/db")

local M = {}

local COLUMNS = [[
    id, source_id, manga_id, title, author, artist, description, status,
    genres, cover_path, thumbnail_url, added_at, last_chapter_id,
    last_read_at, chapters_total, chapters_read, favorite
]]

-- Adds or updates an explicit favorite (favorite = 1). `added_at` is only
-- overwritten when the caller supplies one explicitly (the old behavior).
local UPSERT_SQL = [[
INSERT INTO manga_library (
    source_id, manga_id, title, author, artist, description, status,
    genres, cover_path, thumbnail_url, added_at, favorite
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
ON CONFLICT(source_id, manga_id) DO UPDATE SET
    title = excluded.title,
    author = excluded.author,
    artist = excluded.artist,
    description = excluded.description,
    status = excluded.status,
    genres = excluded.genres,
    cover_path = COALESCE(excluded.cover_path, manga_library.cover_path),
    thumbnail_url = excluded.thumbnail_url,
    added_at = CASE WHEN ? = 1 THEN excluded.added_at ELSE manga_library.added_at END,
    favorite = 1
]]

-- Auto-adds a series that is being read (favorite = 0) or refreshes an
-- existing row's last_read_at. On conflict it keeps the favorite flag and any
-- metadata already stored, filling only empty fields (and growing
-- chapters_total when the source reports more chapters).
local TOUCH_SQL = [[
INSERT INTO manga_library (
    source_id, manga_id, title, author, artist, description, status,
    genres, cover_path, thumbnail_url, added_at, last_read_at,
    chapters_total, favorite
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
ON CONFLICT(source_id, manga_id) DO UPDATE SET
    title = CASE WHEN COALESCE(manga_library.title, '') = ''
        THEN excluded.title ELSE manga_library.title END,
    author = CASE WHEN COALESCE(manga_library.author, '') = ''
        THEN excluded.author ELSE manga_library.author END,
    artist = CASE WHEN COALESCE(manga_library.artist, '') = ''
        THEN excluded.artist ELSE manga_library.artist END,
    description = CASE WHEN COALESCE(manga_library.description, '') = ''
        THEN excluded.description ELSE manga_library.description END,
    status = CASE WHEN COALESCE(manga_library.status, '') = ''
        THEN excluded.status ELSE manga_library.status END,
    genres = CASE WHEN COALESCE(manga_library.genres, '') IN ('', '[]')
        THEN excluded.genres ELSE manga_library.genres END,
    cover_path = COALESCE(excluded.cover_path, manga_library.cover_path),
    thumbnail_url = CASE WHEN COALESCE(manga_library.thumbnail_url, '') = ''
        THEN excluded.thumbnail_url ELSE manga_library.thumbnail_url END,
    last_read_at = excluded.last_read_at,
    chapters_total = CASE
        WHEN excluded.chapters_total IS NOT NULL
            AND (manga_library.chapters_total IS NULL
                OR excluded.chapters_total > manga_library.chapters_total)
        THEN excluded.chapters_total ELSE manga_library.chapters_total END
]]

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

local function as_text(value)
    if type(value) == "string" then return value end
    if type(value) == "number" then return tostring(value) end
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

local function as_int(value)
    local number = tonumber(value)
    if not number or number ~= number then return nil end
    return math.floor(number)
end

local function as_bool(value)
    if value == true or value == 1 then return true end
    if value == false or value == 0 then return false end
    if type(value) == "string" then
        local lowered = value:lower()
        if lowered == "true" or lowered == "1" then return true end
        if lowered == "false" or lowered == "0" then return false end
    end
    return nil
end

local function normalize_genre_list(values)
    local list = {}
    if type(values) ~= "table" then return list end
    for _i, value in ipairs(values) do
        if type(value) == "string" then
            list[#list + 1] = value
        elseif type(value) == "number" then
            list[#list + 1] = tostring(value)
        end
    end
    return list
end

local function encode_genres(genres)
    if genres == nil then return "[]" end
    if type(genres) == "string" then
        if genres == "" then return "[]" end
        local ok, decoded = pcall(json.decode, genres)
        if not ok or type(decoded) ~= "table" then
            return nil, "genres must be a JSON array"
        end
        genres = decoded
    end
    if type(genres) ~= "table" then
        return nil, "genres must be a table or JSON string"
    end
    local list = normalize_genre_list(genres)
    if #list == 0 then return "[]" end
    local ok, encoded = pcall(json.encode, list)
    if not ok or type(encoded) ~= "string" then
        return nil, "could not encode genres: " .. tostring(encoded)
    end
    return encoded
end

local function decode_genres(raw)
    if type(raw) ~= "string" or raw == "" then return {} end
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" then return {} end
    return normalize_genre_list(decoded)
end

local function row_to_manga(row)
    return {
        id = row.id,
        source_id = as_text(row.source_id),
        manga_id = as_text(row.manga_id),
        title = row.title,
        author = row.author,
        artist = row.artist,
        description = row.description,
        status = row.status,
        genres = decode_genres(row.genres),
        cover_path = row.cover_path,
        thumbnail_url = row.thumbnail_url,
        added_at = row.added_at,
        last_chapter_id = row.last_chapter_id,
        last_read_at = row.last_read_at or row.effective_last_read_at,
        chapters_total = row.chapters_total,
        chapters_read = row.chapters_read,
        favorite = row.favorite == nil and true or row.favorite == 1,
    }
end

-- Adds or updates a favorite. Returns the library row id on success, or
-- nil, err for malformed input or SQLite failures.
function M.add(manga)
    if type(manga) ~= "table" then
        return nil, "manga must be a table"
    end
    local source_id = as_id(manga.source_id) or as_id(manga.sourceId)
    if not source_id then return nil, "manga.source_id is required" end
    local manga_id = as_id(manga.manga_id) or as_id(manga.mangaId) or as_id(manga.id)
    if not manga_id then return nil, "manga.manga_id is required" end
    local title = as_text(manga.title)
    if not title or title == "" then return nil, "manga.title is required" end
    local raw_genres = manga.genres
    if raw_genres == nil and type(manga.genre) == "table" then raw_genres = manga.genre end
    local genres_json, genres_err = encode_genres(raw_genres)
    if not genres_json then return nil, genres_err end
    local explicit_added_at = as_time(manga.added_at)
    local added_at = explicit_added_at or os.time()
    local explicit_flag = explicit_added_at and 1 or 0
    local library_id, err = db.withDB(function(conn)
        local ok, run_err = db.run(conn, UPSERT_SQL,
            source_id,
            manga_id,
            title,
            as_text(manga.author),
            as_text(manga.artist),
            as_text(manga.description),
            as_text(manga.status),
            genres_json,
            as_text(manga.cover_path or manga.coverPath),
            as_text(manga.thumbnail_url or manga.thumbnailUrl),
            added_at,
            explicit_flag)
        if not ok then return nil, run_err end
        local rows, query_err = db.query(conn, [[
SELECT id FROM manga_library
WHERE source_id = ? AND manga_id = ? LIMIT 1
]], source_id, manga_id)
        if not rows then return nil, query_err end
        if #rows == 0 then return nil, "favorite was not stored" end
        return rows[1].id
    end)
    if not library_id then return nil, err end
    return library_id
end

-- Records that a series is being read (the reader's auto-add/touch). Creates
-- a favorite = 0 row with the supplied metadata and last_read_at, or, when
-- the series is already in the library, keeps its favorite flag and existing
-- metadata, fills empty fields and updates last_read_at. Returns the stored
-- row (as M.get_by_manga returns it), or nil, err.
function M.touch(manga)
    if type(manga) ~= "table" then
        return nil, "manga must be a table"
    end
    local source_id = as_id(manga.source_id) or as_id(manga.sourceId)
    if not source_id then return nil, "manga.source_id is required" end
    local manga_id = as_id(manga.manga_id) or as_id(manga.mangaId) or as_id(manga.id)
    if not manga_id then return nil, "manga.manga_id is required" end
    local title = as_text(manga.title)
    if not title or title == "" then title = "Manga " .. manga_id end
    local raw_genres = manga.genres
    if raw_genres == nil and type(manga.genre) == "table" then raw_genres = manga.genre end
    local genres_json, genres_err = encode_genres(raw_genres)
    if not genres_json then return nil, genres_err end
    local added_at = as_time(manga.added_at) or os.time()
    local last_read_at = as_time(manga.last_read_at) or os.time()
    local chapters_total = as_int(manga.chapters_total or manga.chaptersTotal)
    if chapters_total and chapters_total <= 0 then chapters_total = nil end
    local row, err = db.withDB(function(conn)
        local ok, run_err = db.run(conn, TOUCH_SQL,
            source_id,
            manga_id,
            title,
            as_text(manga.author),
            as_text(manga.artist),
            as_text(manga.description),
            as_text(manga.status),
            genres_json,
            as_text(manga.cover_path or manga.coverPath),
            as_text(manga.thumbnail_url or manga.thumbnailUrl),
            added_at,
            last_read_at,
            chapters_total)
        if not ok then return nil, run_err end
        local rows, query_err = db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_library
WHERE source_id = ? AND manga_id = ? LIMIT 1
]], source_id, manga_id)
        if not rows then return nil, query_err end
        if #rows == 0 then return nil, "manga was not stored" end
        return row_to_manga(rows[1])
    end)
    if not row then return nil, err end
    return row
end

-- Removes a library row (and its progress rows via ON DELETE CASCADE).
function M.remove(source_id, manga_id)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local ok, err = db.withDB(function(conn)
        return db.run(conn,
            "DELETE FROM manga_library WHERE source_id = ? AND manga_id = ?",
            sid, mid)
    end)
    if not ok then return nil, err end
    return true
end

-- Sets the favorite flag on a library row. Turning it off keeps the row (and
-- its reading progress) when the series has been read; a row that was never
-- read is deleted so an unfavorited series does not linger in the library.
-- Turning it on requires an existing row (use M.add to create one).
function M.set_favorite(source_id, manga_id, favorite)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local flag = as_bool(favorite)
    if flag == nil then return nil, "favorite must be a boolean" end
    local ok, err = db.withDB(function(conn)
        if flag then
            local rows, query_err = db.query(conn, [[
SELECT id FROM manga_library
WHERE source_id = ? AND manga_id = ? LIMIT 1
]], sid, mid)
            if not rows then return nil, query_err end
            if #rows == 0 then return nil, "manga is not in the library" end
            local updated, update_err = db.run(conn,
                "UPDATE manga_library SET favorite = 1 WHERE id = ?", rows[1].id)
            if not updated then return nil, update_err end
            return true
        end
        local rows, query_err = db.query(conn, [[
SELECT id, last_read_at,
    EXISTS(SELECT 1 FROM manga_progress
           WHERE manga_progress.library_id = manga_library.id) AS has_progress
FROM manga_library
WHERE source_id = ? AND manga_id = ? LIMIT 1
]], sid, mid)
        if not rows then return nil, query_err end
        if #rows == 0 then return true end
        local row = rows[1]
        local has_progress = row.has_progress == 1 or row.has_progress == true
        if not has_progress and row.last_read_at == nil then
            local deleted, delete_err = db.run(conn,
                "DELETE FROM manga_library WHERE id = ?", row.id)
            if not deleted then return nil, delete_err end
            return true
        end
        local updated, update_err = db.run(conn, [[
UPDATE manga_library SET
    favorite = 0,
    last_read_at = COALESCE(last_read_at, (
        SELECT MAX(read_at) FROM manga_progress
        WHERE manga_progress.library_id = manga_library.id))
WHERE id = ?
]], row.id)
        if not updated then return nil, update_err end
        return true
    end)
    if not ok then return nil, err end
    return true
end

-- True when the row exists and is marked as a favorite.
function M.is_favorite(source_id, manga_id)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then return false, "source_id and manga_id are required" end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, [[
SELECT 1 AS found FROM manga_library
WHERE source_id = ? AND manga_id = ? AND favorite = 1 LIMIT 1
]], sid, mid)
    end)
    if not rows then return false, err end
    return #rows > 0
end

-- Returns all favorites (favorite = 1), most recently added first.
function M.list()
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_library
WHERE favorite = 1
ORDER BY added_at DESC, id DESC
]])
    end)
    if not rows then return nil, err end
    local favorites = {}
    for _i, row in ipairs(rows) do
        favorites[#favorites + 1] = row_to_manga(row)
    end
    return favorites
end

-- Returns every row the Manga book source shows in the regular library:
-- favorites plus series that have been read (last_read_at or progress rows).
-- Unread, unfavorited rows are left out. Most recently read/added first.
function M.list_all()
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[,
    COALESCE(last_read_at, (
        SELECT MAX(read_at) FROM manga_progress
        WHERE manga_progress.library_id = manga_library.id
    )) AS effective_last_read_at
FROM manga_library
WHERE favorite = 1
    OR last_read_at IS NOT NULL
    OR EXISTS(SELECT 1 FROM manga_progress
              WHERE manga_progress.library_id = manga_library.id)
ORDER BY COALESCE(last_read_at, (
    SELECT MAX(read_at) FROM manga_progress
    WHERE manga_progress.library_id = manga_library.id
), added_at) DESC, id DESC
]])
    end)
    if not rows then return nil, err end
    local all = {}
    for _i, row in ipairs(rows) do
        all[#all + 1] = row_to_manga(row)
    end
    return all
end

-- Returns one library row by its row id, or nil when it does not exist.
function M.get(library_id)
    local id = as_library_id(library_id)
    if not id then return nil, "invalid library id" end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_library WHERE id = ? LIMIT 1
]], id)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_manga(rows[1])
end

-- Convenience lookup used when a screen only knows the source/manga ids.
function M.get_by_manga(source_id, manga_id)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_library WHERE source_id = ? AND manga_id = ? LIMIT 1
]], sid, mid)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_manga(rows[1])
end

return M
